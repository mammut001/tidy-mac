import Foundation
import Observation

/// 「Git 工作树」的状态。找工作树要读个人文件夹；删除交给终端里的 git。
@MainActor
@Observable
final class WorktreesModel {
    private(set) var worktrees: [Worktree] = []
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: WorktreeScanner
    @ObservationIgnored private let scanGate = ScanGate()

    init(access: any DevRootAccessing, scanner: WorktreeScanner = WorktreeScanner()) {
        self.access = access
        self.scanner = scanner
    }

    var hasAccess: Bool { access.hasHomeAccess }
    /// 供概览检查复用的仓库查找器（与项目构建产物共用同一次遍历）。
    var scannerForDiscovery: WorktreeScanner { scanner }
    /// 交给终端的脚本写在哪里（个人文件夹授权下，见 TerminalLauncher）。
    var terminalStaging: TerminalScriptStaging { TerminalScriptStaging(access: access) }
    var totalSize: Int64 { worktrees.filter { !$0.isOutsideHome }.reduce(0) { $0 + $1.size } }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    /// `requireFresh`：刚授权了新位置或刚在终端里删过东西，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    func scan(priority: TaskPriority = .utility, repositories: [URL]? = nil, requireFresh: Bool = false) async {
        guard await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard let home = access.beginHome() else { return }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let found = await runCancellable(priority: priority) { isCancelled in
            scanner.scan(home: home.url, repositories: repositories, isCancelled: isCancelled)
        }
        home.end()
        // 被取消：结果不完整，保留上一次的。
        guard !Task.isCancelled else { return }
        discarded = false
        worktrees = found
        scannedAt = Date()
    }
}

/// 「临时文件」的状态：/tmp 与系统临时文件夹，各授权一次。
@MainActor
@Observable
final class TempFilesModel {
    private(set) var items: [TempItem] = []
    private(set) var grantedRoots: Set<TempRoot> = []
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false
    private(set) var isCleaning = false
    private(set) var lastResult: (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)?
    /// 上一次写清理记录失败了：提示用户。
    private(set) var logSaveFailed = false
    /// 动过哪些临时文件、去了哪里（直接删除的不可恢复）。
    private(set) var log: [DevCleanupLogEntry] = []

    @ObservationIgnored private let access: any TempRootAccessing
    @ObservationIgnored private let requestAccess: @MainActor (TempRoot) -> Bool
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let scanner: TempScanner
    @ObservationIgnored private let logStore: DevCleanupLog
    @ObservationIgnored private let scanGate = ScanGate()

    init(
        access: any TempRootAccessing = BookmarkTempRootAccess(),
        requestAccess: @escaping @MainActor (TempRoot) -> Bool = { BookmarkTempRootAccess.request($0) },
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        scanner: TempScanner = TempScanner(),
        logStore: DevCleanupLog = .tempFiles
    ) {
        self.access = access
        self.requestAccess = requestAccess
        self.mutator = mutator
        self.scanner = scanner
        self.logStore = logStore
        grantedRoots = access.grantedRoots()
        log = logStore.load()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    var preselectedIDs: Set<String> { Set(items.filter(\.isPreselected).map(\.id)) }
    /// 现在能勾选的（不是还在改的、里面没有 git 工作树的）。
    var selectableIDs: Set<String> { Set(items.filter(\.isSelectable).map(\.id)) }

    func grant(_ root: TempRoot) async {
        guard requestAccess(root) else { return }
        grantedRoots = access.grantedRoots()
        // 新授权的位置必须真的扫一次：正在跑的那次扫描是在授权之前开始的，看不到它。
        await scan(requireFresh: true)
    }

    private func beginAll() -> (roots: [TempRoot: URL], end: () -> Void) {
        var roots: [TempRoot: URL] = [:]
        var ends: [@Sendable () -> Void] = []
        for root in TempRoot.allCases {
            if let session = access.begin(root) {
                roots[root] = session.url
                ends.append(session.end)
            }
        }
        return (roots, { ends.forEach { $0() } })
    }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    /// `requireFresh`：刚授权了新位置，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    func scan(priority: TaskPriority = .utility, requireFresh: Bool = false) async {
        // 正在扫就等它：它是被取消（比如切走又切回）而作废的，就由这次接着扫。
        guard !isCleaning, await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard !isCleaning else { return }
        grantedRoots = access.grantedRoots()
        let session = beginAll()
        guard !session.roots.isEmpty else { session.end(); return }
        isScanning = true
        defer { isScanning = false }
        let roots = session.roots
        let scanner = scanner
        let found = await runCancellable(priority: priority) { isCancelled in
            scanner.scan(roots: roots, now: Date(), isCancelled: isCancelled)
        }
        session.end()
        // 被取消：结果不完整，保留上一次的。
        guard !Task.isCancelled else { return }
        discarded = false
        items = found
        scannedAt = Date()
    }

    /// 把勾选的项移到废纸篓，或直接删除。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明，并保留勾选）。
    @discardableResult
    func trash(ids: Set<String>, permanently: Bool = false) async -> Bool {
        guard !ids.isEmpty, !isCleaning, !isScanning else { return false }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && $0.isSelectable }
        let session = beginAll()
        let roots = session.roots
        let scanner = scanner
        let mutator = mutator
        // 直接删除是重 I/O，按 .utility 跑；移到废纸篓只是改名，保持 .userInitiated。
        let logStore = logStore
        let now = Date()
        // 每项动过就写一次记录（中途退出或崩溃不丢）。批量结束时只补写逐条写入失败的那些：
        // 已经写过的（哪怕已经被上限淘汰）不能再写一遍，否则会把这一批后面的记录挤掉。
        let entry: @Sendable (TempRemoval) -> DevCleanupLogEntry = { removal in
            DevCleanupLogEntry(id: removal.id, at: now, homeRelativePath: removal.path,
                               size: removal.freed, trashPath: removal.trashPath,
                               isComplete: removal.isComplete ? nil : false)
        }
        let unwritten = RemovalBox()
        let result = await runDetached(priority: DevCleanupModel.deletionPriority(permanently: permanently)) {
            scanner.trash(selected, roots: roots, now: Date(), mutator: mutator, permanently: permanently,
                          onItem: { removal in
                              if !logStore.append([entry(removal)]) { unwritten.append(removal) }
                          })
        }
        session.end()
        let unwrittenRemovals = unwritten.all
        if !unwrittenRemovals.isEmpty {
            logSaveFailed = !logStore.append(unwrittenRemovals.map(entry))
        }
        log = logStore.load()
        lastResult = (result.moved.count, result.moved.reduce(0) { $0 + $1.freed }, result.skipped, permanently,
                      result.moved.filter { !$0.isComplete }.count)
        isCleaning = false
        await scan()
        return true
    }
}

/// 清理过程中收集逐条写入失败的临时文件记录（后台线程写、界面线程读）。
final class RemovalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var removals: [TempRemoval] = []

    func append(_ removal: TempRemoval) { lock.withLock { removals.append(removal) } }
    var all: [TempRemoval] { lock.withLock { removals } }
}
