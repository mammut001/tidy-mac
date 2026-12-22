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

    func scan(priority: TaskPriority = .utility, repositories: [URL]? = nil) async {
        guard !isCleaning, await scanGate.acquire() else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard let home = access.beginHome() else { return }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let found = await runCancellable(priority: priority) { isCancelled in
            scanner.scan(home: home.url, now: Date(), repositories: repositories, isCancelled: isCancelled)
        }
        home.end()
        // 被取消：结果不完整，保留上一次的。
        guard !Task.isCancelled else { return }
        discarded = false
        items = found
        scannedAt = Date()
    }

    /// 删除勾选的构建产物。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明，并保留勾选）。
    @discardableResult
    func remove(ids: Set<String>, permanently: Bool = false) async -> Bool {
        guard !ids.isEmpty, !isCleaning, !isScanning, let home = access.beginHome() else { return false }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && $0.isSelectable }
        let scanner = scanner
        let mutator = mutator
        let logStore = logStore
        let homeURL = home.url
        let now = Date()
        // 每项动过就写一次记录（中途退出或崩溃不丢）。批量结束时只补写逐条写入失败的那些：
        // 已经写过的（哪怕已经被上限淘汰）不能再写一遍，否则会把这一批后面的记录挤掉。
        let entry: @Sendable (ProjectArtifactRemoval) -> DevCleanupLogEntry = { removal in
            DevCleanupLogEntry(id: removal.id, at: now, homeRelativePath: Self.logPath(removal.item.path, home: homeURL),
                               size: removal.freed, trashPath: removal.trashPath,
                               isComplete: removal.isComplete ? nil : false)
        }
        let unwritten = ArtifactRemovalBox()
        // runDetached 而不是 `await Task.detached{}.value`：后者从主线程等会把 .utility 提级。
        let result = await runDetached(priority: .utility) {
            scanner.remove(selected, home: homeURL, now: Date(), mutator: mutator, permanently: permanently,
                           onItem: { removal in
                               if !logStore.append([entry(removal)]) { unwritten.append(removal) }
                           })
        }
        home.end()
        let unwrittenRemovals = unwritten.all
        if !unwrittenRemovals.isEmpty {
            logSaveFailed = !logStore.append(unwrittenRemovals.map(entry))
        }
        log = logStore.load()
        lastResult = (result.removed.count, result.removed.reduce(0) { $0 + $1.freed }, result.skipped, permanently,
                      result.removed.filter { !$0.isComplete }.count)
        lastSkipReasons = result.skippedReasons
        lastTrim = nil
        isCleaning = false
        await scan()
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

/// 清理过程中收集逐条写入失败的构建产物记录（后台线程写、界面线程读）。
final class ArtifactRemovalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var removals: [ProjectArtifactRemoval] = []

    func append(_ removal: ProjectArtifactRemoval) { lock.withLock { removals.append(removal) } }
    var all: [ProjectArtifactRemoval] { lock.withLock { removals } }
}
