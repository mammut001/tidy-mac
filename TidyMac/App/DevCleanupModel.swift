import Foundation
import Observation

/// 「开发者空间」清理的状态。与下载目录的 `AppModel` 分开：两者的位置、授权和记录都互不相干。
@MainActor
@Observable
final class DevCleanupModel {
    private(set) var report: DevCleanupReport = .empty
    private(set) var isScanning = false
    private(set) var isCleaning = false
    /// 正在补算建议／受保护位置的大小。
    private(set) var isMeasuringNotices = false
    private(set) var grantedRoots: Set<DevRoot> = []
    /// 授权了整个个人文件夹（一次授权，所有位置都能访问）。
    private(set) var hasHomeAccess = false
    private(set) var log: [DevCleanupLogEntry] = []
    /// 上一次清理的结果，供界面说明（腾出多少、几项没动、为什么、几项没删干净）。
    private(set) var lastResult: (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)?
    /// 上一次写清理记录失败了：提示用户。
    private(set) var logSaveFailed = false
    /// 在终端里运行过命令后的提示：放在模型里，切走再切回页面也还在。
    var terminalNote: String?
    /// 在终端里运行过命令：回到 Tidy Mac 时重新检查（保留两次机会，放在模型里免得切走页面就丢）。
    @ObservationIgnored var rescanState = RescanOnActivateState()

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let logStore: DevCleanupLog
    @ObservationIgnored private let runningApps: @Sendable () -> Set<String>
    /// 现在有没有编译器或构建工具在运行（DerivedData 的守卫，规则 14）。
    @ObservationIgnored private let buildRunning: @Sendable () -> Bool
    @ObservationIgnored private let requestAccess: @MainActor (DevRoot) -> Bool
    @ObservationIgnored private let requestHome: @MainActor () -> Bool
    @ObservationIgnored private let revokeHomeAction: @MainActor () -> Void
    @ObservationIgnored private let scanner: DevCacheScanner
    /// 清理页成功授权个人文件夹后的回调（用于自动尝试恢复失效的整理目录授权）。
    @ObservationIgnored var onHomeGranted: (@MainActor () -> Void)?
    /// 成功移除个人文件夹授权后的回调（清空依赖个人文件夹的各页结果，并重扫开发者空间）。
    @ObservationIgnored var onHomeRevoked: (@MainActor () -> Void)?
    /// 每次扫描加一：旧扫描补算出的大小不能写进新结果。
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    /// 正在进行的补算是不是定时检查发起的：暂停时只停定时检查的补算，不停用户手动发起的。
    @ObservationIgnored private var measureStartedByScheduledRun = false
    @ObservationIgnored private let scanGate = ScanGate()

    init(
        access: any DevRootAccessing = BookmarkDevRootAccess(),
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        logStore: DevCleanupLog = .standard,
        runningApps: @escaping @Sendable () -> Set<String> = { DevCleanupService.runningBundleIDs() },
        buildRunning: @escaping @Sendable () -> Bool = { TempScanner.isBuildRunning() },
        requestAccess: @escaping @MainActor (DevRoot) -> Bool = { BookmarkDevRootAccess.request($0) },
        requestHome: @escaping @MainActor () -> Bool = { BookmarkDevRootAccess.requestHome() },
        revokeHome: @escaping @MainActor () -> Void = { BookmarkDevRootAccess.revokeHome() },
        scanner: DevCacheScanner = DevCacheScanner()
    ) {
        self.access = access
        self.mutator = mutator
        self.logStore = logStore
        self.runningApps = runningApps
        self.requestAccess = requestAccess
        self.requestHome = requestHome
        self.revokeHomeAction = revokeHome
        self.scanner = scanner
        self.buildRunning = buildRunning
        grantedRoots = access.grantedRoots()
        hasHomeAccess = access.hasHomeAccess
        log = logStore.load()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    /// 访问层（概览量空间分布时要用整个个人文件夹）。
    var rootAccess: any DevRootAccessing { access }

    /// 弹窗授权个人文件夹并刷新授权状态，不等扫描完成。
    @discardableResult
    func requestHomeGrantOnly(notifyApp: Bool = true) -> Bool {
        guard requestHome() else { return false }
        refreshGrants()
        if notifyApp {
            onHomeGranted?()
        }
        return true
    }

    /// 移除个人文件夹的授权（任何一种清理进行中都不允许）。
    @discardableResult
    func revokeHome() -> Bool {
        guard !isCleaning, !CleanupActivity.isBusy else { return false }
        revokeHomeAction()
        terminalNote = nil
        rescanState = RescanOnActivateState()
        refreshGrants()
        onHomeRevoked?()
        return true
    }

    /// 一次授权整个个人文件夹；成功后重新扫描。
    @discardableResult
    func grantHome() async -> Bool {
        guard requestHomeGrantOnly() else { return false }
        // 正在跑的那次扫描是在授权之前开始的，看不到刚能访问的位置：必须再扫一次。
        await scan(requireFresh: true)
        return true
    }

    private func refreshGrants() {
        // 授权、移除授权都会改变书签验证的结果：先清掉缓存，再重新验证。
        access.invalidateCache()
        grantedRoots = access.grantedRoots()
        hasHomeAccess = access.hasHomeAccess
    }

    /// 请求一个位置的访问权；成功后重新扫描。
    func grant(_ root: DevRoot) async {
        guard requestAccess(root) else { return }
        refreshGrants()
        // 正在跑的那次扫描是在授权之前开始的，看不到这个位置：必须再扫一次。
        await scan(requireFresh: true)
    }

    /// 开始访问所有已授权的位置；返回位置表和结束访问的闭包。
    private func beginAll() -> (roots: [DevRoot: URL], end: () -> Void) {
        var roots: [DevRoot: URL] = [:]
        var ends: [@Sendable () -> Void] = []
        for root in DevRoot.allCases {
            if let session = access.begin(root) {
                roots[root] = session.url
                ends.append(session.end)
            }
        }
        return (roots, { ends.forEach { $0() } })
    }

    /// 扫描默认在 .utility 优先级跑：电脑卡的时候不跟前台抢磁盘（定时检查传 .background）。
    /// `requireFresh`：刚授权了新位置，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    /// `scheduled`：这次扫描是不是由定时检查发起的（暂停时只停定时检查的补算，取消后也不再续跑补算）。
    func scan(priority: TaskPriority = .utility, requireFresh: Bool = false, scheduled: Bool = false) async {
        guard !isCleaning, await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        isScanning = true
        defer {
            isScanning = false
            scanGate.finish(discarded: discarded)
        }
        refreshGrants()
        let session = beginAll()
        let homeSession = access.beginHome()
        defer {
            homeSession?.end()
            session.end()
        }
        let roots = session.roots
        let homeURL = homeSession?.url
        let running = runningApps()
        let scanner = scanner
        let buildRunning = buildRunning
        generation += 1
        let current = generation
        measureTask?.cancel()
        measureStartedByScheduledRun = false
        isMeasuringNotices = false
        // 先出可以清理的项；只给建议、受保护的大目录随后在后台补算大小。
        // 扫描要读几十万个文件的元数据，不能和你手上的工作（编译等）抢磁盘：默认 .utility，定时检查用 .background。
        let scanned = await runCancellable(priority: priority) { isCancelled in
            scanner.scan(.init(roots: roots, runningBundleIDs: running, now: Date(), buildRunning: buildRunning, homeURL: homeURL), sizeNotices: false, isCancelled: isCancelled)
        }
        // 被取消：扫描器返回的是空的、不完整的结果，保留上一次的。
        guard !Task.isCancelled else {
            // 定时检查被取消（暂停）：不再重新启动补算，等下一次检查再算。
            // 用户发起的扫描被取消：上一次的结果留着，但它的补算刚被上面停掉了；
            // 没算完大小的行不能一直停在「计算中」，这里接着补算保留的那些。
            if !scheduled {
                measureNotices(generation: current, priority: priority, scheduled: false)
            }
            return
        }
        discarded = false
        report = scanned
        // 自动重查机会用完（或手动重查已重置）后，成功扫完再收起终端提示；还剩机会时留着提示。
        if !rescanState.isArmed { terminalNote = nil }
        measureNotices(generation: current, priority: priority, scheduled: scheduled)
    }

    private func measureNotices(generation current: Int, priority: TaskPriority, scheduled: Bool) {
        let notices = report.notices.filter { $0.size == nil && $0.measuresSize }
        guard !notices.isEmpty else { return }
        isMeasuringNotices = true
        measureStartedByScheduledRun = scheduled
        let session = beginAll()
        let roots = session.roots
        let scanner = scanner
        measureTask = Task { [weak self] in
            let sizes = await runCancellable(priority: priority) { isCancelled in
                scanner.measureNotices(notices, home: roots, isCancelled: isCancelled)
            }
            session.end()
            guard let self, self.generation == current, !Task.isCancelled else { return }
            self.report.notices = self.report.notices.map { notice in
                var copy = notice
                if copy.size == nil { copy.size = sizes[notice.id] }
                return copy
            }
            self.isMeasuringNotices = false
            self.measureStartedByScheduledRun = false
        }
    }

    /// 补算还没测出大小的大目录（例如定时检查的补算被暂停停掉后，用户重新打开开发者空间页）。
    func measureMissingNotices() {
        guard !isScanning, !isCleaning, !isMeasuringNotices else { return }
        measureNotices(generation: generation, priority: .utility, scheduled: false)
    }

    /// 暂停时停掉定时检查发起的补算大小（用户发起的补算不受影响）。
    func stopScheduledMeasuring() {
        guard measureStartedByScheduledRun else { return }
        measureTask?.cancel()
        measureStartedByScheduledRun = false
        isMeasuringNotices = false
    }

    /// 等补算大小结束（测试与快照用）。
    func waitForNoticeSizes() async {
        await measureTask?.value
    }

    /// 删除任务的优先级：直接删除是重 I/O，走 .utility；移到废纸篓只是改名。
    nonisolated static func deletionPriority(permanently: Bool) -> TaskPriority {
        permanently ? .utility : .userInitiated
    }

    /// 把勾选的项移到废纸篓，或直接删除（移动前逐项再核对）。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明，并保留勾选）。
    /// `isCancelled`：概览里一次清掉所有建议项时点「停止」，处理完手上这一项就停下（已经动过的照常记录）。
    /// `rescan`：批量清理传 false，移动全部结束后再统一在后台重扫，避免停止和后续来源干等。
    @discardableResult
    func trash(ids: Set<String>, permanently: Bool = false,
               isCancelled: @escaping @Sendable () -> Bool = { false },
               rescan: Bool = true) async -> Bool {
        guard !ids.isEmpty, !isCleaning, !isScanning else { return false }
        isCleaning = true
        let selected = report.candidates.filter { ids.contains($0.id) && $0.blockedBy == nil }
        let session = beginAll()
        let homeSession = access.beginHome()
        let roots = session.roots
        let homeURL = homeSession?.url
        let runningApps = runningApps
        let mutator = mutator
        let scanner = scanner
        let buildRunning = buildRunning
        // 直接删除要逐个 unlink 几十万个文件，按 .utility 跑（同时压低磁盘 I/O 档位，别拖慢正在编译的机器）；
        // 移到废纸篓只是改名，很快，保持 .userInitiated。
        let logStore = logStore
        // 移到废纸篓时按 50 条或 1 秒攒批写；直接删除时每项立刻落盘。
        // 批量结束或中途退出时一定把剩下的写掉，写失败的条目在 finish() 里补写一次。
        let logBatcher = DevCleanupLogBatcher(logStore: logStore, immediate: permanently)
        let result = await runDetached(priority: Self.deletionPriority(permanently: permanently)) {
            defer { logBatcher.flushPending() }
            return DevCleanupService.trash(selected, permanently: permanently, roots: roots, runningBundleIDs: runningApps,
                                           mutator: mutator, scanner: scanner, buildRunning: buildRunning,
                                           homeURL: homeURL, isCancelled: isCancelled,
                                           onItem: { entry in logBatcher.append(entry) })
        }
        homeSession?.end()
        session.end()
        let saved = logBatcher.finish()
        if !result.moved.isEmpty {
            logSaveFailed = !saved
        }
        log = logStore.load()
        lastResult = (result.moved.count, result.freedSize, result.skipped.count, permanently, result.incomplete)
        isCleaning = false
        if rescan { await scan() }
        return true
    }
}
