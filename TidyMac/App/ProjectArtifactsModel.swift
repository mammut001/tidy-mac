import Foundation
import Observation

/// 「项目构建产物」的状态：读和删都在个人文件夹的授权里做，都在低优先级（.utility）里跑，免得拖住正在编译的电脑。
@MainActor
@Observable
final class ProjectArtifactsModel {
    private(set) var items: [ProjectArtifact] = []
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false
    private(set) var isCleaning = false
    /// 上次删除：删了几项、腾出多少、跳过几项、是不是直接删除、有几项删到一半没删干净。
    private(set) var lastResult: (removed: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)?
    /// 上次删除里因「在用」而跳过的具体原因计数。
    private(set) var lastSkipReasons: [ProjectArtifactSkipReason: Int] = [:]
    /// 上次精简：哪个文件夹、结果如何。
    private(set) var lastTrim: (path: String, outcome: ProjectArtifactTrimOutcome)?
    /// 个人文件夹顶层因为没权限而列不出来的文件夹（规则 3）：不能把「读不到」说成「没有构建产物」。
    private(set) var unreadableFolders: [String] = []
    /// 上一次写清理记录失败了：界面上要提示，不能让永久删除悄悄没记下来。
    private(set) var logSaveFailed = false
    /// 动过哪些构建产物、去了哪里（直接删除的不可恢复）。
    private(set) var log: [DevCleanupLogEntry] = []

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: ProjectArtifactScanner
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let logStore: DevCleanupLog
    @ObservationIgnored private let scanGate = ScanGate()

    init(access: any DevRootAccessing, scanner: ProjectArtifactScanner = ProjectArtifactScanner(),
         mutator: any FileSystemMutating = POSIXFileSystemMutator(),
         logStore: DevCleanupLog = .projectArtifacts) {
        self.access = access
        self.scanner = scanner
        self.mutator = mutator
        self.logStore = logStore
        log = logStore.load()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    var preselectedIDs: Set<String> { Set(items.filter(\.isPreselected).map(\.id)) }
    var preselectedSize: Int64 { items.filter(\.isPreselected).reduce(0) { $0 + $1.size } }
    /// 现在能勾选整个删掉的。
    var selectableSize: Int64 { items.filter(\.isSelectable).reduce(0) { $0 + $1.size } }
    /// 没在编译的 Rust target「精简」能腾出的（保留当前构建）。和 `selectableSize` 有重叠：同一个 target 要么精简、要么整个删。
    var trimmableSize: Int64 { items.filter(\.canTrim).reduce(0) { $0 + $1.trimmableSize } }
    /// 暂时动不了的：正在编译的 Rust target，三天内构建过的其他产物。
    var blockedSize: Int64 { items.filter { !$0.isSelectable }.reduce(0) { $0 + $1.size } }

    /// 清空依赖个人文件夹的扫描结果（保留清理记录）。
    func clearResults() {
        items = []
        unreadableFolders = []
        scannedAt = .distantPast
    }

    func scan(priority: TaskPriority = .utility, repositories: [URL]? = nil,
              discovery: WorktreeScanner.RepositoryDiscovery? = nil) async {
        guard !isCleaning, await scanGate.acquire() else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard let home = access.beginHome() else {
            if !access.hasHomeAccess { clearResults() }
            return
        }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let outcome = await runCancellable(priority: priority) { isCancelled -> (items: [ProjectArtifact], unreadable: [String]) in
            // 概览检查已经把仓库列表和「哪些顶层文件夹没权限读」找好了，直接用；单独打开这一页时自己找。
            // 仓库查找走 `scanner.repositories`（测试会替换它），「没权限读」只看个人文件夹顶层一层。
            let found: [URL]
            let unreadable: [String]
            if let discovery {
                found = repositories ?? discovery.repositories
                unreadable = discovery.unreadableFolders
            } else if let repositories {
                found = repositories
                unreadable = []
            } else {
                found = scanner.repositories(home.url)
                unreadable = FileInspection.unreadableChildren(of: home.url)
            }
            let items = scanner.scan(home: home.url, now: Date(), repositories: found, isCancelled: isCancelled)
            return (items, unreadable)
        }
        home.end()
        // 被取消：结果不完整，保留上一次的；授权已移除：清空旧结果，不把扫描期间的数据写回去。
        guard !Task.isCancelled else { return }
        guard access.hasHomeAccess else {
            clearResults()
            return
        }
        discarded = false
        items = outcome.items
        unreadableFolders = outcome.unreadable
        scannedAt = Date()
    }

    /// 删除勾选的构建产物。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明，并保留勾选）。
    /// `isCancelled`：概览里一次清掉所有建议项时点「停止」，处理完手上这一项就停下。
    /// `rescan`：批量清理传 false，移动全部结束后再统一在后台重扫，避免停止和后续来源干等。
    @discardableResult
    func remove(ids: Set<String>, permanently: Bool = false,
                isCancelled: @escaping @Sendable () -> Bool = { false },
                rescan: Bool = true) async -> Bool {
        guard !ids.isEmpty, !isCleaning, !isScanning, let home = access.beginHome() else { return false }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && $0.isSelectable }
        let scanner = scanner
        let mutator = mutator
        let logStore = logStore
        let homeURL = home.url
        let now = Date()
        // 移到废纸篓时按 50 条或 1 秒攒批写；直接删除时每项立刻落盘。
        // 批量结束或中途退出时一定把剩下的写掉，写失败的条目在 finish() 里补写一次。
        let entry: @Sendable (ProjectArtifactRemoval) -> DevCleanupLogEntry = { removal in
            DevCleanupLogEntry(id: removal.id, at: now, homeRelativePath: Self.logPath(removal.item.path, home: homeURL),
                               size: removal.freed, trashPath: removal.trashPath,
                               isComplete: removal.isComplete ? nil : false)
        }
        let logBatcher = DevCleanupLogBatcher(logStore: logStore, immediate: permanently)
        // runDetached 而不是 `await Task.detached{}.value`：后者从主线程等会把 .utility 提级。
        let result = await runDetached(priority: .utility) {
            defer { logBatcher.flushPending() }
            return scanner.remove(selected, home: homeURL, now: Date(), mutator: mutator, permanently: permanently,
                                  isCancelled: isCancelled,
                                  onItem: { removal in logBatcher.append(entry(removal)) })
        }
        home.end()
        let saved = logBatcher.finish()
        if !result.removed.isEmpty {
            logSaveFailed = !saved
        }
        log = logStore.load()
        lastResult = (result.removed.count, result.removed.reduce(0) { $0 + $1.freed }, result.skipped, permanently,
                      result.removed.filter { !$0.isComplete }.count)
        lastSkipReasons = result.skippedReasons
        lastTrim = nil
        isCleaning = false
        if rescan { await scan() }
        return true
    }

    /// 精简一个 Rust target（保留当前构建）。直接删除，记进清理记录（标成「精简」，记实际腾出的大小）。
    /// 返回是否真的做了：正在检查时什么都不做、返回 false。
    @discardableResult
    func trim(id: String) async -> Bool {
        guard !isCleaning, !isScanning, let item = items.first(where: { $0.id == id && $0.canTrim }),
              let home = access.beginHome() else { return false }
        isCleaning = true
        let scanner = scanner
        let outcome = await runDetached(priority: .utility) {
            scanner.trim(item, home: home.url, now: Date())
        }
        home.end()
        if case let .trimmed(freed, _) = outcome, freed > 0 {
            // 精简也是直接删除：记录写不进去同样要提示。
            logSaveFailed = !logStore.append([DevCleanupLogEntry(id: UUID(), at: Date(),
                                                                 homeRelativePath: Self.logPath(item.path, home: home.url),
                                                                 size: freed, trashPath: "", trimmed: true)])
            log = logStore.load()
        }
        lastTrim = (item.path, outcome)
        lastResult = nil
        lastSkipReasons = [:]
        isCleaning = false
        await scan()
        return true
    }

    /// 记录里的路径：个人文件夹里的记相对路径，之外的记绝对路径。
    nonisolated private static func logPath(_ path: String, home: URL) -> String {
        let prefix = home.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}
