import Foundation
import Observation

/// 「Git 工作树」的状态。找工作树要读个人文件夹；删除交给终端里的 git。
@MainActor
@Observable
final class WorktreesModel {
    private(set) var worktrees: [Worktree] = []
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false
    /// 个人文件夹顶层因为没权限而列不出来的文件夹（规则 3）：空列表不能装作「这里没有工作树」。
    private(set) var unreadableFolders: [String] = []
    /// 在终端里运行过命令后的提示：放在模型里，切走再切回页面也还在。
    var note: String?
    /// 在终端里运行过命令：回到 Tidy Mac 时重新检查（放在模型里免得切走页面就丢）。
    @ObservationIgnored var rescanState = RescanOnActivateState()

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

    /// 清空依赖个人文件夹的扫描结果。
    func clearResults() {
        worktrees = []
        unreadableFolders = []
        note = nil
        rescanState = RescanOnActivateState()
        scannedAt = .distantPast
    }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    /// `requireFresh`：刚授权了新位置或刚在终端里删过东西，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    /// `discovery`：概览检查已经找过仓库时传进来，连「哪些文件夹没权限读」一起复用。
    func scan(priority: TaskPriority = .utility, repositories: [URL]? = nil, requireFresh: Bool = false,
              discovery: WorktreeScanner.RepositoryDiscovery? = nil) async {
        guard await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard let home = access.beginHome() else {
            if !access.hasHomeAccess { clearResults() }
            return
        }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let outcome = await runCancellable(priority: priority) { isCancelled -> (found: [Worktree], unreadable: [String]) in
            // 已经有仓库列表（概览检查给的）就不再找一遍；没有才自己找，顺带记下哪些顶层文件夹没权限读。
            let discovery = discovery ?? (repositories == nil
                ? scanner.discoverRepositories(home: home.url, isCancelled: isCancelled) : nil)
            let found = scanner.scan(home: home.url, repositories: repositories ?? discovery?.repositories ?? [],
                                     isCancelled: isCancelled)
            return (found, discovery?.unreadableFolders ?? [])
        }
        home.end()
        // 被取消：结果不完整，保留上一次的；授权已移除：清空旧结果，不把扫描期间的数据写回去。
        guard !Task.isCancelled else { return }
        guard access.hasHomeAccess else {
            clearResults()
            return
        }
        discarded = false
        worktrees = outcome.found
        unreadableFolders = outcome.unreadable
        scannedAt = Date()
        // 自动重查机会用完（或手动重查已重置）后，成功扫完再收起终端提示；还剩机会时留着提示。
        if !rescanState.isArmed { note = nil }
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
    /// 个人文件夹的授权：找 git 工作树时要看「源仓库还在不在」（`.git` 文件指向 `~/…` 里的仓库），
    /// 沙盒里没有个人文件夹会话就列不出来，会被当成活工作树而永远不能选（见 `TempScanner.searchGitWorktree`）。
    @ObservationIgnored private let homeAccess: (any DevRootAccessing)?
    @ObservationIgnored private let requestAccess: @MainActor (TempRoot) -> Bool
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let scanner: TempScanner
    @ObservationIgnored private let logStore: DevCleanupLog
    @ObservationIgnored private let scanGate = ScanGate()

    init(
        access: any TempRootAccessing = BookmarkTempRootAccess(),
        homeAccess: (any DevRootAccessing)? = nil,
        requestAccess: @escaping @MainActor (TempRoot) -> Bool = { BookmarkTempRootAccess.request($0) },
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        scanner: TempScanner = TempScanner(),
        logStore: DevCleanupLog = .tempFiles
    ) {
        self.access = access
        self.homeAccess = homeAccess
        self.requestAccess = requestAccess
        self.mutator = mutator
        self.scanner = scanner
        self.logStore = logStore
        grantedRoots = access.grantedRoots()
        log = logStore.load()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    /// 有个人文件夹授权时，扫描和清理期间一直持有这次会话：找工作树时要能列出 `~` 里的源仓库。
    /// 没授权时返回 nil，`searchGitWorktree` 会保守地当作活工作树（不丢数据，只是清不掉）。
    private func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
        homeAccess?.beginHome()
    }

    /// 现在能不能读到个人文件夹（找工作树时要看源仓库还在不在）。
    var hasHomeAccess: Bool { homeAccess?.hasHomeAccess ?? false }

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
        // 找工作树要看源仓库还在不在（`.git` 文件指向 `~/…`）：整个扫描期间持有个人文件夹会话。
        let home = beginHome()
        isScanning = true
        defer {
            isScanning = false
            home?.end()
        }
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
    /// `isCancelled`：概览里一次清掉所有建议项时点「停止」，处理完手上这一项就停下。
    /// `rescan`：批量清理传 false，移动全部结束后再统一在后台重扫，避免停止和后续来源干等。
    @discardableResult
    func trash(ids: Set<String>, permanently: Bool = false,
               isCancelled: @escaping @Sendable () -> Bool = { false },
               rescan: Bool = true) async -> Bool {
        guard !ids.isEmpty, !isCleaning, !isScanning else { return false }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && $0.isSelectable }
        let session = beginAll()
        let roots = session.roots
        // 动之前会再查一遍工作树（`searchGitWorktree`），同样要看源仓库还在不在。
        let home = beginHome()
        let scanner = scanner
        let mutator = mutator
        // 直接删除是重 I/O，按 .utility 跑；移到废纸篓只是改名，保持 .userInitiated。
        let logStore = logStore
        let now = Date()
        // 移到废纸篓时按 50 条或 1 秒攒批写；直接删除时每项立刻落盘。
        // 批量结束或中途退出时一定把剩下的写掉，写失败的条目在 finish() 里补写一次。
        let entry: @Sendable (TempRemoval) -> DevCleanupLogEntry = { removal in
            DevCleanupLogEntry(id: removal.id, at: now, homeRelativePath: removal.path,
                               size: removal.freed, trashPath: removal.trashPath,
                               isComplete: removal.isComplete ? nil : false)
        }
        let logBatcher = DevCleanupLogBatcher(logStore: logStore, immediate: permanently)
        let result = await runDetached(priority: DevCleanupModel.deletionPriority(permanently: permanently)) {
            defer { logBatcher.flushPending() }
            return scanner.trash(selected, roots: roots, now: Date(), mutator: mutator, permanently: permanently,
                                 onItem: { removal in logBatcher.append(entry(removal)) },
                                 isCancelled: isCancelled)
        }
        session.end()
        // 动完了（含中途取消）再放开个人文件夹会话：`scan()` 会自己再开一次。
        home?.end()
        let saved = logBatcher.finish()
        if !result.moved.isEmpty {
            logSaveFailed = !saved
        }
        log = logStore.load()
        lastResult = (result.moved.count, result.moved.reduce(0) { $0 + $1.freed }, result.skipped, permanently,
                      result.moved.filter { !$0.isComplete }.count)
        isCleaning = false
        if rescan { await scan() }
        return true
    }
}
