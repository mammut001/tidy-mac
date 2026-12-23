import Foundation
import Observation

/// 清理窗口「概览」的状态：磁盘容量、空间分布，以及打开时自动检查、定时检查。
///
/// 只读：它只调用各页的检查（扫描），从不移动文件。规矩见 SpaceOverview.swift 开头。
@MainActor
@Observable
final class CleanupOverviewModel {
    private(set) var capacity: DiskCapacity?
    private(set) var breakdown: SpaceBreakdown
    /// 正在量空间分布（已量完的项会先显示出来）。
    private(set) var isMeasuring = false
    private(set) var isChecking = false
    /// 「清理建议项」结束后正在后台依次重扫跑过的来源（覆盖整个过程，包括来源之间的切换和下载目录重扫）。
    private(set) var isReclaimRescanning = false
    /// 上次完整检查（开发者空间 + 下载目录 + 容量）的时间。
    private(set) var lastCheckedAt: Date
    /// 上一次检查时有没有个人文件夹授权（规则 4）：后来才授权的要重新检查，否则概览会缺几页的数据。
    private(set) var lastCheckHadHomeAccess = false
    /// 定时检查到点了，但电脑正忙（负载高），推迟到下一分钟再看（规则 7）。
    private(set) var scheduledCheckDeferred = false
    /// 移到了废纸篓、还没清空的（按清理记录估计，规则 5）。
    private(set) var pendingTrash: TrashEstimate = .empty
    /// 概览里点了「去处理」：要打开哪一页、聚焦哪一项。目标页出现时取走一次（`takeFocus(for:)`）。
    private(set) var focus: CleanupFocus?
    /// 「清理建议项」窗口状态放在概览模型上，切到别的页时进度、停止按钮和结果窗口不会消失。
    var reclaimBatch: ReclaimBatchModel?
    var schedule: CleanupCheckSchedule {
        didSet { defaults.set(schedule.rawValue, forKey: Self.scheduleKey) }
    }

    static let scheduleKey = "TidyMac.CleanupCheckSchedule.v1"
    static let lastCheckKey = "TidyMac.CleanupLastCheck.v1"
    /// 打开窗口时，上次检查超过这么久才重新检查。
    static let freshness: TimeInterval = 10 * 60
    /// 空间分布要量几百 GB，比较慢：超过这么久才重新量。
    static let breakdownFreshness: TimeInterval = 6 * 3_600

    @ObservationIgnored let dev: DevCleanupModel
    /// AI 会话（可选：测试里可以不提供）。
    @ObservationIgnored let sessions: AgentSessionsModel?
    @ObservationIgnored let worktrees: WorktreesModel?
    @ObservationIgnored let tempFiles: TempFilesModel?
    @ObservationIgnored let simulators: SimulatorsModel?
    @ObservationIgnored let artifacts: ProjectArtifactsModel?
    @ObservationIgnored private let scanDownloads: @MainActor (TaskPriority) async -> Void
    @ObservationIgnored private let downloadRecords: @MainActor () -> [OperationRecord]
    @ObservationIgnored private let homeTrash: URL
    @ObservationIgnored private let analyzer: SpaceAnalyzer
    @ObservationIgnored private let store: SpaceBreakdownStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let readCapacity: @Sendable () -> DiskCapacity?
    @ObservationIgnored private let isSystemBusy: @Sendable () -> Bool
    @ObservationIgnored private let isPaused: @MainActor () -> Bool
    @ObservationIgnored private let probeTrash: @Sendable (String) -> Bool?
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    @ObservationIgnored private var reclaimRescanTask: Task<Void, Never>?
    @ObservationIgnored private var reclaimRescanGeneration = 0
    /// 正在跑的定时检查。定时器每分钟都会来一次，而检查跑完之前 `lastCheckedAt` 不变：
    /// 不记下来，每次滴答都会再排一次检查，暂停之后排在后面的那次还会接着扫。
    @ObservationIgnored private var scheduledTask: Task<Void, Never>?
    /// 定时检查正在跑：它末尾起的空间分布测量也属于它，暂停时要一起停。
    @ObservationIgnored private var scheduledRunActive = false
    /// 正在量的那次空间分布是定时检查起的。
    @ObservationIgnored private var measurementStartedByScheduledRun = false
    @ObservationIgnored private let checkGate = ScanGate()
    @ObservationIgnored private var generation = 0
    /// 这次启动以来检查过没有：各页的检查结果不存盘。
    @ObservationIgnored private var hasCheckedThisLaunch = false
    /// 正在跑的那次检查开始时有没有个人文件夹授权。
    @ObservationIgnored private var runningCheckHadHomeAccess = false
    /// 个人文件夹授权被移除的次数：跨过一次移除的那次检查不能算「带授权的检查」。
    @ObservationIgnored private var homeRevocations = 0

    init(
        dev: DevCleanupModel,
        sessions: AgentSessionsModel? = nil,
        worktrees: WorktreesModel? = nil,
        tempFiles: TempFilesModel? = nil,
        simulators: SimulatorsModel? = nil,
        artifacts: ProjectArtifactsModel? = nil,
        scanDownloads: @escaping @MainActor (TaskPriority) async -> Void,
        downloadRecords: @escaping @MainActor () -> [OperationRecord] = { [] },
        homeTrash: URL = BookmarkDevRootAccess.realHome.appendingPathComponent(".Trash", isDirectory: true),
        analyzer: SpaceAnalyzer = SpaceAnalyzer(),
        store: SpaceBreakdownStore = .standard,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        readCapacity: @escaping @Sendable () -> DiskCapacity? = { DiskCapacity.current() },
        isSystemBusy: @escaping @Sendable () -> Bool = { SystemLoad.isBusyNow() },
        isPaused: @escaping @MainActor () -> Bool = { false },
        probeTrash: @escaping @Sendable (String) -> Bool? = { TrashEstimate.probeTrashPath($0) }
    ) {
        self.dev = dev
        self.sessions = sessions
        self.worktrees = worktrees
        self.tempFiles = tempFiles
        self.simulators = simulators
        self.artifacts = artifacts
        self.scanDownloads = scanDownloads
        self.downloadRecords = downloadRecords
        self.homeTrash = homeTrash
        self.analyzer = analyzer
        self.store = store
        self.defaults = defaults
        self.now = now
        self.readCapacity = readCapacity
        self.isSystemBusy = isSystemBusy
        self.isPaused = isPaused
        self.probeTrash = probeTrash
        breakdown = store.load() ?? .empty
        lastCheckedAt = defaults.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        schedule = defaults.string(forKey: Self.scheduleKey).flatMap(CleanupCheckSchedule.init(rawValue:)) ?? .daily
        capacity = readCapacity()
    }

    /// 打开概览时调用：上次检查不久就只更新容量，否则重新检查。
    /// 上次检查不久、但应用刚启动：各页的结果只在内存里，还是空的，也要检查一次（否则概览显示「0」）。
    /// 上次检查之后才授权了个人文件夹：那一次检查看不到构建产物、AI 会话、工作树和模拟器，也要重新检查。
    func refreshIfStale() async {
        capacity = readCapacity()
        refreshPendingTrash()
        // 上次检查时还没有个人文件夹授权、现在有了：那一次检查看不到构建产物、AI 会话、工作树和模拟器，
        // 必须重新检查（而且只认请求之后才开始的扫描），否则概览会一直缺这几页，底部却显示刚检查过。
        let authorizationChanged = hasCheckedThisLaunch && dev.hasHomeAccess && !lastCheckHadHomeAccess
        if !hasCheckedThisLaunch || now().timeIntervalSince(lastCheckedAt) >= Self.freshness || authorizationChanged {
            await check(requireFresh: authorizationChanged && !runningCheckHadHomeAccess)
        } else if needsBreakdown {
            measureBreakdown()
        }
    }

    /// 定时检查（每分钟调用一次，到点才真的检查）。暂停或没授权就不检查。
    /// 电脑正忙（负载高）时不检查，下一分钟再看（规则 7）；真检查时在 .background 优先级跑。
    func runScheduledCheckIfDue() async {
        guard !isPaused() else { return }
        // 已经有一次在跑（或正在跑的那次是别的入口发起的）：直接回去。
        // 定时器每分钟都会来，排进 ScanGate 只会让暂停之后又多扫一遍。
        guard scheduledTask == nil, !isChecking else { return }
        guard dev.hasHomeAccess || !dev.grantedRoots.isEmpty,
              schedule.isDue(last: lastCheckedAt, now: now()) else { return }
        guard !isSystemBusy() else {
            scheduledCheckDeferred = true
            return
        }
        scheduledCheckDeferred = false
        let task = Task { [weak self] in
            guard let self else { return }
            self.scheduledRunActive = true
            defer { self.scheduledRunActive = false }
            await self.check(priority: .background)
        }
        scheduledTask = task
        await task.value
        scheduledTask = nil
    }

    /// 暂停时停掉正在跑的定时检查（用户按「暂停」就是不要再动磁盘）。
    ///
    /// 只停定时检查这一次：从概览页发起的检查是用户自己点的，`ScanGate` 会让它在被丢弃的那次之后接手。
    func cancelScheduledCheck() {
        scheduledTask?.cancel()
        // 检查跑完了、正在量空间分布，也是这次定时检查的一部分：一起停。
        if measurementStartedByScheduledRun, isMeasuring {
            measureTask?.cancel()
        }
        // 开发者空间里由定时检查发起的大目录补算也要一起停。
        dev.stopScheduledMeasuring()
    }

    /// 个人文件夹授权被移除：各页依赖个人文件夹的结果已被清空，之前那次「带授权的检查」不再算数；
    /// 不改 `lastCheckedAt`，以免定时检查立刻到期。重新授权后，`refreshIfStale()` 会自动再做一次完整检查。
    func homeAccessRevoked() {
        lastCheckHadHomeAccess = false
        runningCheckHadHomeAccess = false
        homeRevocations += 1
    }

    /// 完整检查：容量、开发者空间、下载目录，必要时重新量空间分布。
    /// 扫描默认在 .utility 优先级跑（规则 7），不跟前台抢磁盘。
    /// `requireFresh`：刚授权了个人文件夹，必须接上请求之后才开始的那次扫描（见 `ScanGate`）。
    func check(remeasure: Bool = false, priority: TaskPriority = .utility, requireFresh: Bool = false) async {
        // 正在检查就等它：它是被取消（比如切走又切回概览页）而作废的，就由这次接着检查。
        guard await checkGate.acquire(requireFresh: requireFresh) else { return }
        // 这次检查开始时有没有个人文件夹授权：检查完成时记下来，之后授权了就靠它决定要不要重新检查。
        let hadHomeAccess = dev.hasHomeAccess
        let revocationsAtStart = homeRevocations
        runningCheckHadHomeAccess = hadHomeAccess
        var discarded = true
        isChecking = true
        defer {
            isChecking = false
            runningCheckHadHomeAccess = false
            checkGate.finish(discarded: discarded)
        }
        // 任何一次检查都算数：之前因为忙而推迟的定时检查不用再提示。
        scheduledCheckDeferred = false
        capacity = readCapacity()
        // 每一步之间查一次取消：被取消后不要再去开下一个整盘扫描（比如 AI 会话的大文件解析）。
        guard !Task.isCancelled else { return }
        await dev.scan(priority: priority, requireFresh: requireFresh, scheduled: scheduledRunActive)
        guard !Task.isCancelled else { return }
        await scanDownloads(priority)
        guard !Task.isCancelled else { return }
        await sessions?.scan(priority: priority)
        guard !Task.isCancelled else { return }
        // 工作树和项目构建产物都在同一次概览检查里时，只找一次仓库列表并共享，避免把 ~/ 走两遍。
        // 顺带记下「哪些顶层文件夹没权限读」：两个页面都要用它说明结果不完整（规则 3）。
        let discovery: WorktreeScanner.RepositoryDiscovery?
        if let worktrees, artifacts != nil, let home = dev.rootAccess.beginHome() {
            let homeURL = home.url
            let scanner = worktrees.scannerForDiscovery
            let found = await runCancellable(priority: priority) { isCancelled in
                scanner.discoverRepositories(home: homeURL, isCancelled: isCancelled)
            }
            home.end()
            guard !Task.isCancelled else { return }
            discovery = found
        } else {
            discovery = nil
        }
        let sharedRepositories = discovery?.repositories
        await worktrees?.scan(priority: priority, repositories: sharedRepositories, discovery: discovery)
        guard !Task.isCancelled else { return }
        await tempFiles?.scan(priority: priority)
        guard !Task.isCancelled else { return }
        await simulators?.scan(priority: priority)
        guard !Task.isCancelled else { return }
        await artifacts?.scan(priority: priority, repositories: sharedRepositories, discovery: discovery)
        // 检查中途被取消：各页保留上一次的结果，这次不算「检查过」。
        guard !Task.isCancelled else { return }
        discarded = false
        lastCheckedAt = now()
        hasCheckedThisLaunch = true
        lastCheckHadHomeAccess = hadHomeAccess && homeRevocations == revocationsAtStart
        defaults.set(lastCheckedAt, forKey: Self.lastCheckKey)
        refreshPendingTrash()
        if remeasure || needsBreakdown { measureBreakdown(priority: priority) }
    }

    /// 重新读一次磁盘容量（便宜）：确认框要知道磁盘是不是快满了。
    func refreshCapacity() {
        capacity = readCapacity()
    }

    /// 磁盘快满了（规则 5）。读不到容量时当作没满。
    var isDiskLow: Bool { capacity?.isLow ?? false }

    // MARK: 可腾出空间汇总

    /// 模拟器页查过之后，模拟器的数字以那一页为准（不再按开发者空间的「建议」算）。
    var scannedSimulators: SimulatorsModel? {
        simulators.flatMap { $0.scannedAt == .distantPast ? nil : $0 }
    }

    var devReclaimable: ReclaimableSummary {
        var summary = dev.report.reclaimable
        if scannedSimulators != nil {
            summary.advisory -= dev.report.notices.filter { $0.owner == .simulator && !$0.isProtected }
                .reduce(0) { $0 + ($1.size ?? 0) }
        }
        return summary
    }

    // 规则 4：每一页只算现在能选的；正在用的单独记，不算可腾出。
    /// 测试副本下次跑测试会重新创建：放心删；其余设备要你看一眼；开着的算正在用。
    var simulatorsSummary: ReclaimableSummary {
        scannedSimulators.map { ReclaimableSummary.simulators(devices: $0.devices, clones: $0.testClones, kept: $0.kept) } ?? ReclaimableSummary()
    }

    /// 项目构建产物：两周没构建过的放心删，其余要你看一眼；最近构建过的算正在用。
    var artifactsSummary: ReclaimableSummary {
        artifacts.map { ReclaimableSummary.artifacts($0.items) } ?? ReclaimableSummary()
    }

    var tempSummary: ReclaimableSummary {
        tempFiles.map { ReclaimableSummary.temp($0.items) } ?? ReclaimableSummary()
    }

    var worktreesSummary: ReclaimableSummary {
        worktrees.map { ReclaimableSummary.worktrees($0.worktrees, artifacts: artifacts?.items ?? []) } ?? ReclaimableSummary()
    }

    /// AI 会话一律要你自己确认，算进「需要你确认」；正在进行的算正在用。
    var sessionsSummary: ReclaimableSummary {
        sessions.map { ReclaimableSummary.sessions($0.report.sessions) } ?? ReclaimableSummary()
    }

    /// 跨页合计的可腾出空间（下载目录的结果在 AppModel 里，由调用方传进来）。
    func reclaimableSummary(downloads: ReclaimableSummary) -> ReclaimableSummary {
        devReclaimable + downloads + simulatorsSummary + artifactsSummary + tempSummary
            + worktreesSummary + sessionsSummary
    }

    // MARK: 废纸篓

    /// 按各页的清理记录重新估计还在废纸篓里的（只 lstat 记录里的位置，不列废纸篓）。
    func refreshPendingTrash() {
        let logEntries = dev.log + (artifacts?.log ?? []) + (tempFiles?.log ?? [])
        var items = logEntries.filter { !$0.isPermanent }.map {
            TrashEstimateItem(at: $0.at, size: $0.size, trashPath: $0.trashPath)
        }
        items += TrashEstimate.items(from: downloadRecords(), homeTrash: homeTrash)
        items += TrashEstimate.items(from: sessions?.log ?? [])
        guard !items.isEmpty else { pendingTrash = .empty; return }
        let home = dev.rootAccess.beginHome()
        defer { home?.end() }
        pendingTrash = TrashEstimate.make(items: items, now: now(), probe: probeTrash)
    }

    // MARK: 去处理

    /// 概览里点了「去处理」：记下要聚焦的项，再由界面切到那一页。
    func requestFocus(_ scope: CleanupWindow.CleanupScope, itemID: String) {
        focus = CleanupFocus(scope: scope, itemID: itemID)
    }

    /// 目标页取走要聚焦的项（只取一次；不是这一页的不动）。
    /// 页面拿到后勾上那一项（若能选）、滚过去；删除照样要那一页的确认。
    func takeFocus(for scope: CleanupWindow.CleanupScope) -> String? {
        guard let focus, focus.scope == scope else { return nil }
        self.focus = nil
        return focus.itemID
    }

    /// 一次授权个人文件夹，然后马上检查。授权之前开始的检查看不到新位置，必须扫一次之后才开始的结果。
    func grantHome() async {
        guard dev.requestHomeGrantOnly() else { return }
        await check(remeasure: true, requireFresh: true)
    }

    private var needsBreakdown: Bool {
        dev.hasHomeAccess && !isMeasuring
            && now().timeIntervalSince(breakdown.measuredAt) >= Self.breakdownFreshness
    }

    /// 在后台量空间分布；量完一项就显示一项。
    ///
    /// 定时检查传 `.background`：那时没人看着，用的是电脑空下来的时间。量一个位置要占一个全进程的磁盘名额
    /// （DerivedData、模拟器这类是一整棵树，一个名额能占几十秒）。后台任务把名额全占了，
    /// 用户这时点「重新检查」就只能干等。所以后台最多用 `maxParallel - 1` 个，始终留一个给用户发起的扫描。
    func measureBreakdown(priority: TaskPriority = .utility) {
        guard !isMeasuring, let home = dev.rootAccess.beginHome() else { return }
        isMeasuring = true
        measurementStartedByScheduledRun = scheduledRunActive
        generation += 1
        let current = generation
        var configured = self.analyzer
        if priority == .background {
            configured.maxParallel = max(1, min(configured.maxParallel, DiskWalk.maxParallel - 1))
        }
        let analyzer = configured
        let stamp = now()
        let previous = breakdown
        // 边量边显示：先清空本次的结果，旧结果还在磁盘上，量完再覆盖。
        breakdown = SpaceBreakdown(items: [], unmeasured: previous.unmeasured, measuredAt: previous.measuredAt)
        let sink: @Sendable (SpaceItem) -> Void = { [weak self] item in
            Task { @MainActor in self?.receive(item, generation: current) }
        }
        measureTask = Task { [weak self] in
            let result = await runCancellable(priority: priority) { isCancelled in
                analyzer.measure(home: home.url, now: stamp, isCancelled: isCancelled, progress: sink)
            }
            home.end()
            guard let self, self.generation == current else { return }
            if Task.isCancelled {
                self.breakdown = previous
            } else {
                self.breakdown = result
                self.store.save(result)
            }
            self.isMeasuring = false
        }
    }

    /// 取消正在进行的空间分布测量：磁盘遍历真的会停，界面恢复成上一次的结果。
    func cancelBreakdown() {
        measureTask?.cancel()
    }

    private func receive(_ item: SpaceItem, generation current: Int) {
        guard generation == current, isMeasuring,
              !breakdown.items.contains(where: { $0.id == item.id }) else { return }
        breakdown.items.append(item)
        breakdown.items.sort { $0.size > $1.size }
    }

    /// 等空间分布量完（测试用）。
    func waitForBreakdown() async {
        await measureTask?.value
    }

    /// 「清理建议项」结束后，在后台依次重新检查真正跑过的来源（包括下载目录）。
    /// 整个期间保持 `isReclaimRescanning = true`，避免在旧列表上重新打开清理弹窗。
    func startReclaimRescan(sources: [ReclaimBatchModel.Source], scanDownloads: @escaping @MainActor () async -> Void) {
        guard !sources.isEmpty else { return }
        reclaimRescanGeneration += 1
        let current = reclaimRescanGeneration
        isReclaimRescanning = true
        let previous = reclaimRescanTask
        reclaimRescanTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                if self.reclaimRescanGeneration == current {
                    self.isReclaimRescanning = false
                }
            }
            for source in sources {
                switch source {
                case .developer:
                    await self.dev.scan(priority: .utility)
                case .buildArtifacts:
                    await self.artifacts?.scan(priority: .utility)
                case .tempFiles:
                    await self.tempFiles?.scan(priority: .utility)
                case .downloads:
                    await scanDownloads()
                }
            }
            self.refreshPendingTrash()
        }
    }

    /// 等「清理建议项」的后台重扫完成（测试用）。
    func waitForReclaimRescan() async {
        await reclaimRescanTask?.value
    }
}

/// 概览里点「去处理」时要打开的页和那一项（各页自己的 ID：开发者空间是相对路径，构建产物和工作树是绝对路径，
/// 模拟器是 UDID 或 `LargestItem.testClonesID`，临时文件是 `TempItem.id`，下载目录是相对路径）。
struct CleanupFocus: Equatable, Sendable {
    let scope: CleanupWindow.CleanupScope
    let itemID: String
}

/// 「最大的几项」里的一项（规则 6）：跨页的单个可清理项。
struct LargestItem: Identifiable, Equatable, Sendable {
    enum Status: Sendable, Equatable {
        /// 规则给的建议项（只是标签，不会自动勾上）。
        case suggested
        /// 列出来了，要你自己判断。
        case needsReview
        /// 正在用，现在选不了。
        case inUse
        /// 要在「终端」里用官方命令处理（模拟器、工作树）。
        case terminal
    }

    /// 模拟器页的「测试用的设备副本」那一项。
    static let testClonesID = "simulator.testClones"
    /// 开发者空间里「某个 App 正在运行」那一行。
    static func blockedAppID(_ bundleID: String) -> String { "blocked:" + bundleID }

    var id: String { "\(scope)|\(itemID)" }
    let scope: CleanupWindow.CleanupScope
    let itemID: String
    let name: String
    /// 给人看的路径（个人文件夹里的用 ~ 开头）。
    let path: String
    let size: Int64
    let status: Status
    /// 已经算在别的页（例如「项目构建产物」）里、这里扣掉的大小。
    var excludedSize: Int64 = 0
}

/// 从各页已经查过的数据里挑出最大的几项（不读磁盘）。
@MainActor
enum LargestItems {
    static let limit = 6

    static func top(_ items: [LargestItem], limit: Int = limit) -> [LargestItem] {
        Array(items.filter { $0.size > 0 }.sorted { $0.size > $1.size }.prefix(limit))
    }

    static func dev(_ report: DevCleanupReport, includeSimulatorNotices: Bool) -> [LargestItem] {
        let candidates = report.candidates.filter { $0.blockedBy == nil || $0.isInUseBlock }.map { candidate in
            LargestItem(scope: .developer, itemID: candidate.id, name: DeveloperCleanupView.title(for: candidate),
                        path: "~/" + candidate.homeRelativePath, size: candidate.size,
                        status: candidate.isInUseBlock ? .inUse : candidate.isPreselected ? .suggested : .needsReview)
        }
        // 对应 App 正在运行的：开发者空间那一页把它们合成每个 App 一行，这里也一样，「去处理」才找得到那一行。
        let blocked = report.blockedApps.map { app in
            LargestItem(scope: .developer, itemID: LargestItem.blockedAppID(app.bundleID),
                        name: String(localized: "\(DeveloperCleanupView.appName(app.bundleID)) 的缓存"),
                        path: String(localized: "\(app.count) 项"), size: app.size, status: .inUse)
        }
        let notices = report.notices.filter { notice in
            !notice.isProtected && notice.command != nil && (includeSimulatorNotices || notice.owner != .simulator)
        }.map { notice in
            LargestItem(scope: .developer, itemID: notice.id, name: DeveloperCleanupView.noticeTitle(notice),
                        path: "~/" + notice.homeRelativePath, size: notice.size ?? 0, status: .terminal)
        }
        return candidates + blocked + notices
    }

    static func artifacts(_ items: [ProjectArtifact]) -> [LargestItem] {
        items.map { item in
            LargestItem(scope: .buildArtifacts, itemID: item.id, name: item.projectName + " › " + item.relativePath,
                        path: ProjectArtifact.tildePath(item.path), size: item.size,
                        status: !item.isSelectable ? .inUse : item.isPreselected ? .suggested : .needsReview)
        }
    }

    /// 标了「保留」的设备不会整台删：只按能清掉的缓存和日志算，要你确认。
    static func simulators(_ devices: [SimulatorDevice], clones: SimulatorTestClones,
                           kept: Set<String> = []) -> [LargestItem] {
        var items = devices.map { device in
            let isKept = kept.contains(device.udid) && !device.isBooted
            return LargestItem(scope: .simulators, itemID: device.id,
                               name: device.runtime.isEmpty ? device.name : device.name + " · " + device.runtime,
                               path: "~/" + SimulatorScanner.devicesPath + "/" + device.udid,
                               size: isKept ? device.breakdown.cachesAndLogs : device.size,
                               status: device.isBooted ? .inUse : isKept ? .needsReview : .terminal)
        }
        if clones.size > 0 {
            items.append(LargestItem(scope: .simulators, itemID: LargestItem.testClonesID,
                                     name: String(localized: "测试用的设备副本（\(clones.count) 个）"),
                                     path: "~/Library/Developer/XCTestDevices", size: clones.size,
                                     status: clones.anyBooted ? .inUse : .terminal))
        }
        return items
    }

    /// 工作树的大小去掉了「项目构建产物」页已经单独列出的部分（那些在构建产物里各有一行）；锁定的、一天内改动过的算正在用。
    static func worktrees(_ worktrees: [Worktree], artifacts: [ProjectArtifact] = [], now: Date = Date()) -> [LargestItem] {
        let sizes = Worktree.sizesExcludingArtifacts(worktrees, artifacts: artifacts)
        return worktrees.filter { !$0.isMissing && !$0.isHollow && !$0.isOutsideHome }.compactMap { worktree in
            let size = sizes[worktree.id] ?? worktree.size
            guard size > 0 else { return nil }
            let excluded = max(0, worktree.size - size)
            return LargestItem(scope: .worktrees, itemID: worktree.id, name: worktree.repositoryName + " › " + worktree.displayName,
                               path: ProjectArtifact.tildePath(worktree.path), size: size,
                               status: worktree.isLocked || worktree.isRecent(now: now) ? .inUse : .terminal,
                               excludedSize: excluded)
        }
    }

    /// 里面有 git 工作树的临时目录不列：要到「Git 工作树」里清理。
    static func temp(_ items: [TempItem]) -> [LargestItem] {
        items.filter { !$0.isGitWorktree }.map { item in
            LargestItem(scope: .tempFiles, itemID: item.id,
                        name: tempName(item),
                        path: item.displayPath, size: item.size,
                        status: !item.isSelectable ? .inUse : item.isPreselected ? .suggested : .needsReview)
        }
    }

    /// 临时文件在界面上叫什么（Claude Code 会话目录和编译器模块缓存要说明白，不然只看到一串哈希）。
    static func tempName(_ item: TempItem) -> String {
        item.isClaudeSession ? String(localized: "Claude Code 会话临时目录 \(item.name)")
            : item.kind == .compilerModuleCache ? String(localized: "编译器模块缓存 \(item.name)") : item.name
    }

    /// `rootPath`：下载目录的真实路径（用来显示 ~ 路径）。
    static func downloads(_ report: CleanupReport, rootPath: String?) -> [LargestItem] {
        report.candidates.map { candidate in
            let path = rootPath.map { ProjectArtifact.tildePath($0 + "/" + candidate.relativePath) } ?? candidate.relativePath
            return LargestItem(scope: .downloads, itemID: candidate.id, name: candidate.displayName, path: path,
                               size: candidate.size, status: candidate.isPreselected ? .suggested : .needsReview)
        }
    }
}

// MARK: 一次清掉所有建议项

/// 一个来源的清理结果：移走几项、多大、几项没动、几项因停止没开始，以及这一来源是不是整个没能开始。
struct ReclaimSourceOutcome: Sendable, Equatable {
    var moved: Int = 0
    var size: Int64 = 0
    var skipped: Int = 0
    /// 用户点了「停止」，这一来源里还没来得及处理的项数。
    var notStarted: Int = 0
    /// 需要核对的项数（例如操作已执行但记账失败，不能算已移走）。
    var pending: Int = 0
    /// 这一来源因清理记录写入失败而中止了后续操作。
    var loggingFailed = false
    /// 这一来源整个没能开始（正在检查、授权失效、清单已经变化…）：其余来源照常。
    var failed = false

    static let failure = ReclaimSourceOutcome(failed: true)
}

/// 「清理建议项」窗口的状态：确认清单 → 依次调用各页现有的清理函数 → 结果。
///
/// 规矩：
/// 1. 清单只含各页规则里的建议项（`isPreselected`，与「可以放心腾出」同一口径）；
///    AI 会话、Git 工作树、模拟器测试副本从不包含（后两者要在终端里处理）。
/// 2. 确认时用的是打开窗口时的那份清单：确认后新出现的项不加进来，也不会被清掉。
/// 3. 删除一律复用各页现有的清理函数：删除前核对、清理记录、清理中拦住退出都照旧，这里不另写一套。
/// 4. 各来源依次进行；一个来源失败不影响其他来源；点了「停止」就不再开始后面的来源，
///    正在处理的那个来源按它自己的取消方式停下。
@MainActor
@Observable
final class ReclaimBatchModel: Identifiable {
    /// 清单的来源，顺序就是界面上从上到下的顺序。
    enum Source: String, CaseIterable, Identifiable, Sendable {
        case developer, buildArtifacts, tempFiles, downloads

        var id: String { rawValue }

        var title: String {
            switch self {
            case .developer: String(localized: "开发者空间")
            case .buildArtifacts: String(localized: "项目构建产物")
            case .tempFiles: String(localized: "临时文件")
            case .downloads: String(localized: "下载目录")
            }
        }

        var symbol: String {
            switch self {
            case .developer: "hammer"
            case .buildArtifacts: "shippingbox"
            case .tempFiles: "clock.arrow.circlepath"
            case .downloads: "arrow.down.circle"
            }
        }
    }

    /// 清单里的一项（名字、路径、大小都取扫描时的结果）。
    struct Item: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let path: String
        let size: Int64
    }

    /// 一个来源的一组建议项。
    struct Group: Identifiable, Equatable, Sendable {
        let source: Source
        let items: [Item]

        var id: String { source.rawValue }
        var size: Int64 { items.reduce(0) { $0 + $1.size } }
    }

    enum Phase: Equatable, Sendable {
        /// 让你勾选、确认。
        case reviewing
        /// 正在依次处理各来源。
        case running
        /// 处理完了，显示结果。
        case finished
    }

    struct Result: Equatable, Sendable {
        var moved = 0
        var size: Int64 = 0
        var skipped = 0
        /// 用户点了「停止」，还没来得及处理的项数（包含当前来源剩下的和后面没开始的来源）。
        var notStarted = 0
        /// 需要核对的项数（例如已执行但记账失败，不算已移走）。
        var pending = 0
        /// 至少有一个来源因清理记录写入失败而中止了后续操作。
        var loggingFailed = false
        var bySource: [Source: ReclaimSourceOutcome] = [:]
        /// 整个没能清理的来源。
        var failedSources: [Source] = []
        /// 中途点了「停止」，而且确实还有没处理的项。
        var stopped = false
        /// 中途点了「停止」，至少有一个勾选的来源没有开始。
        var hasUnstartedSources = false
    }

    /// 清一个来源：`ids` 是确认时的清单，`stop` 是「停止」按钮的取消信号。
    typealias Runner = @MainActor (_ source: Source, _ ids: Set<String>, _ stop: StopFlag) async -> ReclaimSourceOutcome

    nonisolated let id = UUID()
    /// 打开窗口时的清单（之后不再重读，新出现的项不会加进来）。
    private(set) var groups: [Group]
    private(set) var selected: Set<Source>
    private(set) var phase: Phase = .reviewing
    /// 正在处理哪一个来源（界面显示「正在处理：…」）。
    private(set) var currentSource: Source?
    private(set) var result: Result?
    private(set) var stopRequested = false
    /// 模拟器测试副本还有多大：要在终端里处理，不在清单里，窗口里用一行小字说明。
    let terminalOnlySize: Int64
    /// 磁盘快满了：窗口里加一句「清空废纸篓才真正腾出」的提醒。
    let diskLow: Bool

    @ObservationIgnored private let run: Runner
    @ObservationIgnored private let didFinish: @MainActor () -> Void
    @ObservationIgnored private let stopFlag = StopFlag()

    init(groups: [Group], terminalOnlySize: Int64 = 0, diskLow: Bool = false,
         run: @escaping Runner, didFinish: @escaping @MainActor () -> Void = {}) {
        self.groups = groups
        self.terminalOnlySize = terminalOnlySize
        self.diskLow = diskLow
        self.run = run
        self.didFinish = didFinish
        // 打开时全勾上：用户是点了「清理建议项」才来的。
        selected = Set(groups.map(\.source))
        // 整批清理期间登记为忙碌，让退出、更新和重启检查都把这批当成正在清理。
        CleanupActivity.register(self) { $0.phase == .running }
    }

    func isSelected(_ source: Source) -> Bool { selected.contains(source) }

    func setSelected(_ source: Source, _ isOn: Bool) {
        if isOn { selected.insert(source) } else { selected.remove(source) }
    }

    var selectedGroups: [Group] { groups.filter { selected.contains($0.source) } }
    var selectedCount: Int { selectedGroups.reduce(0) { $0 + $1.items.count } }
    var selectedSize: Int64 { selectedGroups.reduce(0) { $0 + $1.size } }

    /// 依次清理勾上的来源。
    func start() async {
        guard phase == .reviewing else { return }
        phase = .running
        var summary = Result()
        var unstartedSources = false
        for group in groups where selected.contains(group.source) {
            // 停止之后不再开始后面的来源；正在跑的那个来源由它自己的取消方式停下。
            if stopRequested {
                unstartedSources = true
                summary.notStarted += group.items.count
                continue
            }
            currentSource = group.source
            let outcome = await run(group.source, Set(group.items.map(\.id)), stopFlag)
            summary.bySource[group.source] = outcome
            summary.moved += outcome.moved
            summary.size += outcome.size
            summary.skipped += outcome.skipped
            summary.notStarted += outcome.notStarted
            summary.pending += outcome.pending
            if outcome.loggingFailed { summary.loggingFailed = true }
            if outcome.failed { summary.failedSources.append(group.source) }
        }
        summary.hasUnstartedSources = unstartedSources
        summary.stopped = stopRequested && summary.notStarted > 0
        currentSource = nil
        result = summary
        phase = .finished
        didFinish()
    }

    /// 点「停止」：当前来源按它自己的取消方式停下，后面的来源不再开始。
    func stop() {
        guard phase == .running else { return }
        stopRequested = true
        stopFlag.set()
    }
}

/// 从各页已经查过的数据里挑出建议项（不读磁盘），与「可以放心腾出」同一口径。
@MainActor
enum ReclaimSuggestions {
    static func groups(dev: DevCleanupReport, artifacts: [ProjectArtifact], temp: [TempItem],
                       downloads: CleanupReport?, downloadsRoot: String?) -> [ReclaimBatchModel.Group] {
        var groups: [ReclaimBatchModel.Group] = []
        // 开发者空间：规则说可以放心清理、对应 App 也没在运行的那些。
        groups.append(.init(source: .developer, items: sorted(dev.candidates
            .filter { $0.isPreselected && $0.blockedBy == nil }
            .map { candidate in
                ReclaimBatchModel.Item(id: candidate.id, name: DeveloperCleanupView.title(for: candidate),
                                       path: "~/" + candidate.homeRelativePath, size: candidate.size)
            })))
        // 项目构建产物：两周没构建过、项目也没有动静的。
        groups.append(.init(source: .buildArtifacts, items: sorted(artifacts
            .filter { $0.isPreselected && $0.isSelectable }
            .map { item in
                ReclaimBatchModel.Item(id: item.id, name: item.projectName + " › " + item.relativePath,
                                       path: ProjectArtifact.tildePath(item.path), size: item.size)
            })))
        // 临时文件：够旧、里面没有工作树的。
        groups.append(.init(source: .tempFiles, items: sorted(temp
            .filter { $0.isPreselected && $0.isSelectable }
            .map { item in
                ReclaimBatchModel.Item(id: item.id, name: LargestItems.tempName(item), path: item.displayPath, size: item.size)
            })))
        // 下载目录：与那一页的「全选建议项」同一套 ID（原件也在列表里的副本不算）。
        if let downloads {
            let ids = downloads.preselectedIDs
            groups.append(.init(source: .downloads, items: sorted(downloads.candidates
                .filter { ids.contains($0.id) }
                .map { candidate in
                    let path = downloadsRoot.map { ProjectArtifact.tildePath($0 + "/" + candidate.relativePath) }
                        ?? candidate.relativePath
                    return ReclaimBatchModel.Item(id: candidate.id, name: candidate.displayName, path: path, size: candidate.size)
                })))
        }
        return groups.filter { !$0.items.isEmpty }
    }

    private static func sorted(_ items: [ReclaimBatchModel.Item]) -> [ReclaimBatchModel.Item] {
        items.sorted { $0.size > $1.size }
    }
}

extension ReclaimBatchModel {
    /// 从当前报告里找出与打开窗口时确认过的候选内容一致（忽略未索引文件每次随机生成的 `fileID`）的 ID，以及不再一致、应计入跳过的数量。
    static func matchingDownloads(confirmed: [CleanupCandidate], current: [CleanupCandidate]) -> (ids: Set<String>, skipped: Int) {
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ids: Set<String> = []
        var skipped = 0
        for candidate in confirmed {
            if let currentCandidate = currentByID[candidate.id], currentCandidate.matchesConfirmed(candidate) {
                ids.insert(candidate.id)
            } else {
                skipped += 1
            }
        }
        return (ids, skipped)
    }

    /// 执行下载目录这一批：只动与打开窗口时确认过的候选完全一致的项；核对期间若报告被刷新则重算交集重试一次。
    static func runDownloads(confirmed: [CleanupCandidate], app: AppModel, stop: StopFlag) async -> ReclaimSourceOutcome {
        guard app.grant?.status == .active else { return .failure }
        for attempt in 0..<2 {
            let match = matchingDownloads(confirmed: confirmed, current: app.cleanupReport.candidates)
            guard !match.ids.isEmpty else {
                return ReclaimSourceOutcome(skipped: match.skipped)
            }
            do {
                let confirmation = try app.prepareCleanup(ids: match.ids)
                let (plan, dropped) = try await app.makeCleanupPlan(confirmation)
                guard let outcome = await app.execute(plan, chainStop: stop) else { return .failure }
                let succeeded = outcome.plan.items.filter { $0.status == .succeeded }
                let userStopped = outcome.plan.items.filter { $0.status == .skipped && $0.issue == .userStopped }.count
                let abortedNotStarted = outcome.abortedByLoggingFailure
                    ? outcome.plan.items.filter { $0.status == .skipped && $0.issue == nil }.count
                    : 0
                let otherSkipped = outcome.plan.items.filter {
                    $0.status == .skipped
                        && $0.issue != .userStopped
                        && !(outcome.abortedByLoggingFailure && $0.issue == nil)
                }.count
                return ReclaimSourceOutcome(
                    moved: succeeded.count,
                    size: succeeded.reduce(0) { $0 + $1.expectedVersion.size },
                    skipped: otherSkipped + outcome.plan.failedCount + dropped.count + match.skipped,
                    notStarted: userStopped + abortedNotStarted,
                    pending: outcome.plan.pendingReconciliationCount,
                    loggingFailed: outcome.abortedByLoggingFailure
                )
            } catch AppModel.CleanupPlanError.unavailable {
                if attempt == 0 { continue }
                return .failure
            } catch AppModel.CleanupPlanError.nothingLeftAfterVerification {
                return ReclaimSourceOutcome(skipped: confirmed.count)
            } catch {
                return .failure
            }
        }
        return .failure
    }

    /// 真正的清理：一律调用各页现有的清理函数（它们会再核对、写记录、清理中拦住退出）。
    /// 各来源移动时不等待逐项重扫，全部结束后由 `didFinish` 在后台依次重扫真正跑过的来源。
    static func make(overview: CleanupOverviewModel, app: AppModel) -> ReclaimBatchModel {
        let groups = overview.reclaimSuggestions(downloads: app.grant == nil ? nil : app.cleanupReport,
                                                 downloadsRoot: app.grant?.displayPath)
        // 拍下确认时的完整下载目录候选，而不只是 ID：报告在后台刷新后，同 ID 但内容或理由变了的项也不能动。
        let confirmedDownloadIDs = Set(groups.first { $0.source == .downloads }?.items.map(\.id) ?? [])
        let confirmedDownloads = app.cleanupReport.candidates.filter { confirmedDownloadIDs.contains($0.id) }
        @MainActor final class RanSources { var list: [Source] = [] }
        let ranSources = RanSources()
        return ReclaimBatchModel(groups: groups, terminalOnlySize: overview.scannedSimulators?.testClones.size ?? 0,
                                 diskLow: overview.isDiskLow, run: { source, ids, stop in
            ranSources.list.append(source)
            switch source {
            case .developer:
                let live = ids.intersection(overview.dev.report.candidates
                    .filter { $0.isPreselected && $0.blockedBy == nil }
                    .map(\.id))
                let dropped = ids.count - live.count
                guard !overview.dev.isScanning, !overview.dev.isCleaning else { return .failure }
                guard !live.isEmpty else { return ReclaimSourceOutcome(skipped: dropped) }
                let isCancelled: @Sendable () -> Bool = { stop.isSet }
                guard await overview.dev.trash(ids: live, isCancelled: isCancelled, rescan: false),
                      let last = overview.dev.lastResult else { return .failure }
                let notStarted = stop.isSet ? max(0, live.count - last.moved - last.skipped) : 0
                return ReclaimSourceOutcome(moved: last.moved, size: last.freed, skipped: last.skipped + dropped, notStarted: notStarted)
            case .buildArtifacts:
                guard let artifacts = overview.artifacts else { return .failure }
                let live = ids.intersection(artifacts.items
                    .filter { $0.isPreselected && $0.isSelectable }
                    .map(\.id))
                let dropped = ids.count - live.count
                guard !artifacts.isScanning, !artifacts.isCleaning else { return .failure }
                guard !live.isEmpty else { return ReclaimSourceOutcome(skipped: dropped) }
                let isCancelled: @Sendable () -> Bool = { stop.isSet }
                guard await artifacts.remove(ids: live, isCancelled: isCancelled, rescan: false),
                      let last = artifacts.lastResult else { return .failure }
                let notStarted = stop.isSet ? max(0, live.count - last.removed - last.skipped) : 0
                return ReclaimSourceOutcome(moved: last.removed, size: last.freed, skipped: last.skipped + dropped, notStarted: notStarted)
            case .tempFiles:
                guard let tempFiles = overview.tempFiles else { return .failure }
                let live = ids.intersection(tempFiles.items
                    .filter { $0.isPreselected && $0.isSelectable }
                    .map(\.id))
                let dropped = ids.count - live.count
                guard !tempFiles.isScanning, !tempFiles.isCleaning else { return .failure }
                guard !live.isEmpty else { return ReclaimSourceOutcome(skipped: dropped) }
                let isCancelled: @Sendable () -> Bool = { stop.isSet }
                guard await tempFiles.trash(ids: live, isCancelled: isCancelled, rescan: false),
                      let last = tempFiles.lastResult else { return .failure }
                let notStarted = stop.isSet ? max(0, live.count - last.moved - last.skipped) : 0
                return ReclaimSourceOutcome(moved: last.moved, size: last.freed, skipped: last.skipped + dropped, notStarted: notStarted)
            case .downloads:
                let confirmed = confirmedDownloads.filter { ids.contains($0.id) }
                return await runDownloads(confirmed: confirmed, app: app, stop: stop)
            }
        }, didFinish: {
            // 概览里的「已移到废纸篓、还没清空」立刻更新；重扫放到后台依次进行，不拖住结果窗口。
            overview.refreshPendingTrash()
            overview.startReclaimRescan(sources: ranSources.list) {
                await app.scanForCleanup(priority: .utility)
            }
        })
    }
}

extension CleanupOverviewModel {
    /// 「清理建议项」窗口里的清单：各页的建议项，按来源分组（没有建议项的来源不出现）。
    func reclaimSuggestions(downloads: CleanupReport?, downloadsRoot: String?) -> [ReclaimBatchModel.Group] {
        ReclaimSuggestions.groups(dev: dev.report, artifacts: artifacts?.items ?? [], temp: tempFiles?.items ?? [],
                                  downloads: downloads, downloadsRoot: downloadsRoot)
    }

    /// 「最大的几项」（规则 6）：各页已经查过的单项，从大到小。下载目录的结果在 AppModel 里，由界面传进来。
    func largestItems(downloads: CleanupReport?, downloadsRoot: String?, limit: Int = LargestItems.limit) -> [LargestItem] {
        let scannedSimulators = simulators.flatMap { $0.scannedAt == .distantPast ? nil : $0 }
        var items = LargestItems.dev(dev.report, includeSimulatorNotices: scannedSimulators == nil)
        if let artifacts { items += LargestItems.artifacts(artifacts.items) }
        if let scannedSimulators {
            items += LargestItems.simulators(scannedSimulators.devices, clones: scannedSimulators.testClones,
                                             kept: scannedSimulators.kept)
        }
        if let worktrees { items += LargestItems.worktrees(worktrees.worktrees, artifacts: artifacts?.items ?? []) }
        if let tempFiles { items += LargestItems.temp(tempFiles.items) }
        if let downloads { items += LargestItems.downloads(downloads, rootPath: downloadsRoot) }
        return LargestItems.top(items, limit: limit)
    }
}
