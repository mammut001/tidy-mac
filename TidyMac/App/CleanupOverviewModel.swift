import Foundation
import Observation

/// 清理窗口「概览」的状态：磁盘容量、空间分布，以及打开时自动检查、定时检查。
///
/// 只读：它只调用各页的检查（扫描），从不移动文件。
@MainActor
@Observable
final class CleanupOverviewModel {
    private(set) var capacity: DiskCapacity?
    private(set) var breakdown: SpaceBreakdown
    /// 正在量空间分布（已量完的项会先显示出来）。
    private(set) var isMeasuring = false
    private(set) var isChecking = false
    /// 上次完整检查（开发者空间 + 下载目录 + 容量）的时间。
    private(set) var lastCheckedAt: Date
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
    @ObservationIgnored private let scanDownloads: @MainActor () async -> Void
    @ObservationIgnored private let analyzer: SpaceAnalyzer
    @ObservationIgnored private let store: SpaceBreakdownStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let readCapacity: @Sendable () -> DiskCapacity?
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(
        dev: DevCleanupModel,
        sessions: AgentSessionsModel? = nil,
        worktrees: WorktreesModel? = nil,
        tempFiles: TempFilesModel? = nil,
        simulators: SimulatorsModel? = nil,
        artifacts: ProjectArtifactsModel? = nil,
        scanDownloads: @escaping @MainActor () async -> Void,
        analyzer: SpaceAnalyzer = SpaceAnalyzer(),
        store: SpaceBreakdownStore = .standard,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        readCapacity: @escaping @Sendable () -> DiskCapacity? = { DiskCapacity.current() }
    ) {
        self.dev = dev
        self.sessions = sessions
        self.worktrees = worktrees
        self.tempFiles = tempFiles
        self.simulators = simulators
        self.artifacts = artifacts
        self.scanDownloads = scanDownloads
        self.analyzer = analyzer
        self.store = store
        self.defaults = defaults
        self.now = now
        self.readCapacity = readCapacity
        breakdown = store.load() ?? .empty
        lastCheckedAt = defaults.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        schedule = defaults.string(forKey: Self.scheduleKey).flatMap(CleanupCheckSchedule.init(rawValue:)) ?? .daily
        capacity = readCapacity()
    }

    /// 打开概览时调用：上次检查不久就只更新容量，否则重新检查。
    func refreshIfStale() async {
        capacity = readCapacity()
        if now().timeIntervalSince(lastCheckedAt) >= Self.freshness {
            await check()
        } else if needsBreakdown {
            measureBreakdown()
        }
    }

    /// 定时检查（每分钟调用一次，到点才真的检查）。没授权就不检查。
    func runScheduledCheckIfDue() async {
        guard dev.hasHomeAccess || !dev.grantedRoots.isEmpty,
              schedule.isDue(last: lastCheckedAt, now: now()) else { return }
        await check()
    }

    /// 完整检查：容量、开发者空间、下载目录，必要时重新量空间分布。
    func check(remeasure: Bool = false) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        capacity = readCapacity()
        await dev.scan()
        await scanDownloads()
        await sessions?.scan()
        await worktrees?.scan()
        await tempFiles?.scan()
        await simulators?.scan()
        await artifacts?.scan()
        lastCheckedAt = now()
        defaults.set(lastCheckedAt, forKey: Self.lastCheckKey)
        if remeasure || needsBreakdown { measureBreakdown() }
    }

    /// 一次授权个人文件夹，然后马上检查。
    func grantHome() async {
        guard await dev.grantHome() else { return }
        await check(remeasure: true)
    }

    private var needsBreakdown: Bool {
        dev.hasHomeAccess && !isMeasuring
            && now().timeIntervalSince(breakdown.measuredAt) >= Self.breakdownFreshness
    }

    /// 在后台量空间分布；量完一项就显示一项。
    func measureBreakdown() {
        guard !isMeasuring, let home = dev.rootAccess.beginHome() else { return }
        isMeasuring = true
        generation += 1
        let current = generation
        let analyzer = analyzer
        let stamp = now()
        let previous = breakdown
        // 边量边显示：先清空本次的结果，旧结果还在磁盘上，量完再覆盖。
        breakdown = SpaceBreakdown(items: [], unmeasured: previous.unmeasured, measuredAt: previous.measuredAt)
        let sink: @Sendable (SpaceItem) -> Void = { [weak self] item in
            Task { @MainActor in self?.receive(item, generation: current) }
        }
        measureTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                analyzer.measure(home: home.url, now: stamp, isCancelled: { Task.isCancelled }, progress: sink)
            }.value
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
}
