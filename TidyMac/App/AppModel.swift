import Foundation
import SwiftUI
import Observation

/// 应用级状态与依赖装配。
///
/// UI 只在 MainActor 上更新；扫描、解析与推理在后台进行。
/// 只有 `OperationExecutor` 能执行文件变更，界面与模型都通过它提交计划。
@MainActor
@Observable
final class AppModel {
    // MARK: 依赖

    let thresholds: AppThresholds
    let access: any DirectoryAccessing
    let homeAccess: any DevRootAccessing
    /// 请求个人文件夹授权（由 `TidyMacApp.makeCleanupModels` 接上，弱引用 `DevCleanupModel`）。
    @ObservationIgnored var requestHomeAccess: (@MainActor () -> Bool)?
    private let repository: any Repository
    private let scanner: DirectoryScanner
    private let suggester: RuleBasedSuggester
    private let composer: ReviewComposer
    let executor: OperationExecutor
    let reconciliation: ReconciliationService
    let restoreService: RestoreService

    // MARK: 可观察状态

    private(set) var grant: DirectoryGrant? {
        // 分类文件夹名跟随当前授权目录（见 FolderNaming）：执行器、扫描、自动整理都从这里取名字。
        didSet {
            FolderNaming.current = grant?.folderNaming ?? .legacy
            if oldValue?.id != grant?.id || oldValue?.status != grant?.status
                || oldValue?.rootIdentity != grant?.rootIdentity {
                cleanupScopeRevision += 1
                cleanupReport = .empty
                cleanupHashCache.clear()
                cleanupScanFailed = false
                lastScanIssue = nil
            }
        }
    }
    private(set) var reviewItems: [ReviewItem] = []
    private(set) var lastScan: ScanSummary = .empty(at: Date())
    private(set) var records: [OperationRecord] = []
    /// 所有授权目录下「移到废纸篓／从废纸篓恢复」的记录，不过滤当前目录。
    ///
    /// 概览的「已移到废纸篓、还没清空」按记录里废纸篓的绝对位置估算：换过目录、或移除授权之后，
    /// 那些文件还在废纸篓里占着空间，不能跟着当前目录的记录一起消失（也不随移除授权清空）。
    private(set) var trashEstimateRecords: [OperationRecord] = []
    private(set) var restoreCandidates: [RestoreCandidate] = []
    private(set) var hasRetiredGrants = false
    /// 最近一次读取仓储时的所有授权行（含已移除的旧行），供同步的 `autoSortConsentSurvives`
    /// 与 `authorize()` 共用同一个判断函数。
    private var knownGrants: [DirectoryGrant] = []
    /// 别的授权目录下还有整理记录（当前目录没有）。
    ///
    /// 文件夹被改名、所在卷被改名之后重新授权，如果没认出「还是同一个文件夹」，
    /// 历史会看起来是空的；界面据此告诉用户记录还在，而不是说「还没有整理记录」。
    private(set) var hasRecordsInOtherGrants = false
    /// 除当前授权目录外还有操作记录（没有当前授权目录时，只要有任意记录就为 true）。
    private(set) var hasRecordsOutsideCurrentGrant = false
    /// 任意授权目录下存在操作记录或计划，用于判断「清除操作记录…」是否可用。
    private(set) var hasAnyOperationHistory = false
    /// 每周摘要开关开着时，系统通知权限是否已被关闭（只读查询，不改动已保存的开关）。
    private(set) var notificationsDeniedBySystem = false
    private(set) var preferenceRules: [PreferenceRule] = []
    /// 生产仓储初始化失败时只允许查看，不以临时内存记录执行文件操作。
    let storageIssue: String?
    /// 等待启动完成（bootstrap 结束后立即返回）。
    private var bootstrapWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilBootstrapped() async {
        guard !isBootstrapped else { return }
        await withCheckedContinuation { continuation in
            bootstrapWaiters.append(continuation)
        }
    }

    /// 启动后需要用户马上处理的问题（只读状态、待核对操作、状态文件异常等）。
    var hasUrgentStartupIssue: Bool {
        storageIssue != nil || pendingReconciliationCount > 0 || banner?.level == .error || banner?.level == .warning
    }

    private(set) var isBootstrapped = false

    /// 最近一次整理扫描没有正常完成的原因。有值时，现有的建议列表不一定是最新的，
    /// 菜单栏面板据此不显示「没有需要处理的项目」。新一轮扫描开始或换授权时清除。
    enum ScanIssue: Equatable { case failed, cancelled }
    private(set) var lastScanIssue: ScanIssue?

    var settings: AppSettings

    /// 扫描／执行等耗时操作的进行状态。
    private(set) var isScanning = false
    private(set) var scanProgress = 0
    private(set) var isExecuting = false
    private(set) var executionProgress: (done: Int, total: Int) = (0, 0)

    /// 用户可见的错误与提示。
    var banner: Banner? {
        didSet {
            bannerDismissTask?.cancel()
            bannerDismissTask = nil
            guard let banner, banner.level == .info else { return }
            let delay = bannerDismissDelay
            bannerDismissTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, self.banner?.id == banner.id else { return }
                self.banner = nil
            }
        }
    }
    @ObservationIgnored private(set) var bannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private(set) var cancelFallbackTask: Task<Void, Never>?

    /// 分类器状态。
    private(set) var classifierStatus: ClassifierStatus = .disabled

    /// 内容分析状态，与扫描状态分开：模型慢不应让界面卡住。
    private(set) var analysisState: AnalysisState = .idle

    /// 每个文件的分析失败原因，用于单项说明（不弹全屏错误）。
    private(set) var analysisIssues: [UUID: ClassificationFailure] = [:]

    /// 设置与偏好修订号，用于判定分析结果是否已失效。
    private var settingsRevision = 0
    private var preferenceRevision = 0
    /// 分析批次代次：新批次启动或旧批次作废时自增，过期批次不得改写界面状态。
    private var analysisGeneration = 0
    private var analysisTask: Task<Void, Never>?
    /// 外部取消标志：协调器在推理中读取，按钮可立即生效。
    nonisolated let analysisCancelFlag = StopFlag()
    private var currentBatchCancelFlag = StopFlag()

    private let classifierCoordinator: ClassificationCoordinator
    private let settingsStore: any SettingsStoring

    // MARK: M5 持续维护

    private let watcher: any DirectoryWatching
    private let loginItems: any LoginItemManaging
    private let notifications: any NotificationDelivering
    private let dueChecker: DueChecker
    private let digestThrottle: DigestThrottle
    private let autoSorter: AutoSorter
    /// 读取已归档文件的文件系统入口：代价与归档文件数成正比，只在后台线程调用。
    private let archiveReader: FiledArchiveReader

    /// 待处理的到期事项（稍后提醒到期、保留期结束）。
    private(set) var dueItems: [DueItem] = []
    /// 最近一次目录事件的时间，用于界面提示"目录刚有变化"。
    private(set) var lastDirectoryEventAt: Date?
    /// 归档目录事件合并后的刷新：有没有一轮在等。
    private var isOwnArchiveRefreshScheduled = false
    @ObservationIgnored private var ownArchiveRefreshTask: Task<Void, Never>?
    /// 归档目录事件的合并窗口（默认 2 秒，测试可缩短）。
    private let ownArchiveRefreshDelay: Duration
    /// 可选的合并等待回调（测试用闸门确定性地控制窗口何时结束）。
    private let ownArchiveRefreshWait: (@Sendable (Duration) async throws -> Void)?
    /// 顶层事件触发扫描的合并：有没有一轮补扫在等。
    private var isWatchScanScheduled = false
    @ObservationIgnored private var watchScanTask: Task<Void, Never>?
    /// 上一次由目录事件触发的扫描开始时间（单调时钟）。
    private var lastWatchScanStartedAt: ContinuousClock.Instant?
    /// `rescanRequested` 是否由目录事件置位（兑现时也更新事件冷却时间）。
    private var watchRescanPending = false
    /// 顶层事件触发两次扫描的最小间隔（默认 10 秒，测试可缩短）。
    private let watchScanMinInterval: Duration
    /// 可选的事件扫描等待回调（测试用闸门确定性地控制冷却窗口何时结束）。
    private let watchScanWait: (@Sendable (Duration) async throws -> Void)?
    /// 自动整理预览的代次：换目录、移除授权或有更新的刷新开始时加一，丢弃过期结果。
    private var autoSortPreviewGeneration = 0
    /// 正在计算的「开启前预览」对应的代次与目录：期间的例行刷新直接跳过，避免顶掉它。
    private var activeEnablePreview: (generation: Int, grantID: UUID?)?

    struct Banner: Identifiable, Equatable {
        enum Level { case info, warning, error }
        let id = UUID()
        var level: Level
        var text: String
    }

    /// 取消令牌：新一轮扫描会让上一轮的结果失效。
    private var scanGeneration = 0
    private var scanTask: Task<Void, Never>?

    /// 界面会话持有的目录访问权。
    ///
    /// 扫描会自行开启并释放 scope，但预览、Finder 定位和历史查看在扫描之后发生，
    /// 因此界面需要单独持有一份访问权。用户重新授权或切换目录时替换。
    private var uiAccess: GrantAccess?

    /// 跨授权目录的待核对条目。用只读列表展示历史位置，不打开旧授权。
    private(set) var pendingOperationEntries: [PendingOperationEntry] = []
    var pendingReconciliationCount: Int { pendingOperationEntries.count }
    private(set) var isReconcilingHistory = false
    private var isClearingOperationHistory = false
    private var isUpdatingHistory: Bool { isReconcilingHistory || isClearingOperationHistory }

    var canReconcileCurrentDirectory: Bool {
        guard isBootstrapped, storageIssue == nil, let grant, grant.status == .active,
              !isUpdatingHistory, !isScanning, !isExecuting, !grantTransitionInProgress else { return false }
        return pendingOperationEntries.contains { $0.grantID == grant.id }
    }

    // MARK: 自动整理的调度与状态

    /// 自动整理预览：现在能整理几个、几个在等时间、最早什么时候。
    /// 界面据此告诉用户「为什么这些文件还没动」，调度器据此在到点时重新检查。
    private(set) var autoSortPreview: AutoSortPreview = .empty
    /// 最近一次扫描完成的时间，用于定期兜底补扫。
    private(set) var lastScanFinishedAt: Date?
    /// 最近一次完整（未取消、未出错）扫描所属的授权目录 ID。
    /// `lastScanFinishedAt` 是跨目录的会话状态；换目录后不能拿旧目录的扫描当作新目录已扫完。
    private(set) var lastCompletedScanGrantID: UUID?
    /// 最近一次用户取消扫描的时间；30 分钟内定时检查和回到前台不再自己兜底重扫。
    private var scanCancelledAt: Date?
    /// 用户取消扫描后，若扫描期间有待补扫的目录事件，延后几分钟再补扫，避免刚取消就立刻重扫。
    private static let cancelledScanWatchRescanDelay: Duration = .seconds(180)
    /// 用户刚取消过扫描（30 分钟内）：定时检查和回到前台先别自己兜底重扫。
    private var isScanCancellationActive: Bool {
        guard let scanCancelledAt else { return false }
        return clock.now.timeIntervalSince(scanCancelledAt) < 1_800
    }
    /// 本应用刚移动过的文件（顶层名称 → 时间）。用于识别「自己的操作」引起的目录事件，
    /// 避免每次整理完又触发一轮没有意义的扫描。
    private var recentlyMovedSources: [String: Date] = [:]
    /// 扫描或执行期间收到了目录事件。以前这类事件被直接丢弃，文件要等到下一次碰巧的触发才会被看到。
    private var rescanRequested = false
    /// 文件变更计数。扫描期间若发生了文件移动，这次扫描得到的目录快照已经过期，
    /// 不能拿来覆盖较新的状态（否则刚被整理走的文件会被「复活」）。
    private var mutationEpoch = 0
    /// 启动时读取状态遇到的问题（例如状态文件无法读取），启动后提示一次。
    private let startupNotice: String?
    private let bootstrapsAutomatically: Bool
    /// 注入的时钟。到点重检、扫描完成时间都用它，才能用固定时钟测试而不是真的等。
    private let clock: any DateProviding
    /// 下载目录清理扫描的自定义执行者（只给测试注入；为空时走带内存缓存的 `CleanupService.scan`）。
    private let cleanupScan: CleanupScanRun?
    /// 系统是否正忙（菜单栏面板自动检查用；测试可注入）。
    private let isSystemBusy: @Sendable () -> Bool
    /// 提示条自动消失延迟（默认 8 秒，测试可缩短）。
    private let bannerDismissDelay: Duration
    /// 取消分析后的兜底收尾延迟（默认 3 秒，测试可缩短）。
    private let cancelFallbackDelay: Duration
    /// 可选的兜底等待回调（测试用闸门控制触发时机）。
    private let cancelFallbackWait: (@Sendable (Duration) async throws -> Void)?
    /// 可选的扫描稳定性等待回调（测试用闸门确定性地把扫描停在运行中）。
    private let scanWait: (@Sendable (Duration) -> Void)?

    /// 自动整理的停止信号。执行器在每个计划开始时会清掉它自己的停止标志，
    /// 而自动整理一次可能执行好几个计划（每个类别一批）；只靠执行器的标志，
    /// 用户按「停止」「暂停」「关闭自动整理」「移除授权」后，后面几批还会照常移动文件。
    private let autoSortStop = StopFlag()
    /// 手动批量恢复的停止信号（每个文件是一个独立计划，需要跨计划保持停止状态）。
    private let batchRestoreStop = StopFlag()
    /// 当前正在运行的执行来源（自动整理／手动确认批次）。
    /// 关闭自动整理或暂停维护只应停掉自动整理，不能顺带中止用户明确确认过的手动归档或清理。
    private enum ExecutionOrigin {
        case autoSort
        case manual
    }
    private var currentExecutionOrigin: ExecutionOrigin?
    /// 在途的自动整理完整链路计数（含 `runAutoSortIfNeeded` 到 `reclassifyFiledFilesIfNeeded` 之间的衔接）。
    /// 移除或切换授权时要等整条链路退出，不能在两步之间 `isExecuting == false` 的瞬间提前放行。
    private var inFlightAutoSortChains = 0
    /// 正在切换或移除目录授权：在此期间禁止自动整理与重评估继续或启动新批次。
    private var grantTransitionInProgress = false
    /// 等待当前授权切换或恢复结束的调用者（按先来先服务直接移交锁，避免轮询和插队）。
    private var grantTransitionWaiters: [CheckedContinuation<Void, Never>] = []
    /// 上次尝试恢复失效授权的时间（定时检查里节流用）。
    private var lastAccessRetryAt: Date?
    /// 本次运行里自动整理失败过的（身份, 版本）：版本变了或重新打开应用才再试。
    ///
    /// 文件被锁定、卷不支持等情况下文件留在原处且仍然「符合条件」，不记住就会每次扫描
    /// （每个目录事件、每次唤醒、至少每 30 分钟）都提交一次、写一条失败记录。
    /// 用户自己点「现在整理」时不受此限制。
    private var failedAutoSortVersions: [FileIdentity: FileVersion] = [:]
    /// 本次运行里已归档文件纠正失败过的（身份, 版本）：与顶层 `failedAutoSortVersions` 分开存放，
    /// 避免 `runAutoSort` 按顶层文件清理失败记忆时把这里的记录顺手清掉。
    private var failedReclassifyVersions: [FileIdentity: FileVersion] = [:]
    /// 这个卷不支持安全的移动方式（RENAME_EXCL 返回 ENOTSUP，例如 exFAT）。
    /// 记下是哪个授权，之后不再自动整理它，也不每个文件记一条失败。
    private var unsupportedVolumeGrantID: UUID?
    /// 这一轮自动整理刚发现卷不支持安全移动：收尾时提示一次。
    private var showUnsupportedVolumeBanner = false
    /// 卷身份核对没成功（存不进去）：在它解决之前不扫描、不自动整理，
    /// 否则会按旧设备号把每个文件当成「另一个文件」。
    private var volumeIdentityMismatch = false
    /// 卷身份换算失败提示条的 ID：用户点「重新检查」换算成功后，只清掉这一条错误提示。
    private var volumeIdentityMismatchBannerID: UUID?
    /// 「无法访问该目录…」提示条的 ID：恢复或重新激活成功后，只清掉这一条提示。
    private var unavailableGrantBannerID: UUID?

    private func acquireGrantTransition() async {
        if grantTransitionInProgress {
            await withCheckedContinuation { continuation in
                grantTransitionWaiters.append(continuation)
            }
        }
        // 被唤醒时上一任持有者已把锁直接移交给我们。
        grantTransitionInProgress = true
    }

    private func releaseGrantTransition() {
        if let next = grantTransitionWaiters.first {
            grantTransitionWaiters.removeFirst()
            next.resume()
        } else {
            grantTransitionInProgress = false
        }
    }

    private func clearUnavailableGrantBanner() {
        if let unavailableID = unavailableGrantBannerID, banner?.id == unavailableID {
            banner = nil
        }
        unavailableGrantBannerID = nil
    }

    /// 上一次扫描看到的顶层文件夹（不含分类文件夹）。自动整理只处理顶层文件，
    /// 这些文件夹会一直留着；界面据此如实告诉用户，另存网页的配套文件夹也据此识别。
    var topLevelFolderNames: Set<String> {
        Set(lastScan.skipped.lazy.filter { $0.reason == .directory }.map(\.relativePath))
    }
    /// 上一次扫描看到的顶层普通文件夹详情，供整理窗口的「文件夹」分类手动操作。
    private(set) var topLevelFolders: [TopLevelFolder] = []

    /// 已开始／已结束的扫描任务数（结束包含扫描后的自动整理与重评估）。
    /// 两者相等才说明没有扫描在途。靠「观察 isScanning 变成 true」判断扫描有没有发生是不可靠的：
    /// 扫描很快时，轮询根本看不到它为 true。
    private(set) var scansStarted = 0
    private(set) var scansCompleted = 0

    /// 没有任何扫描、整理在进行，且（若会自动启动）启动流程已完成。
    var isIdle: Bool {
        (isBootstrapped || !bootstrapsAutomatically)
            && !isScanning && !isExecuting && inFlightAutoSortChains == 0
            && scansStarted == scansCompleted
    }

    /// 现在重新启动会不会打断正在做的事（自动安装更新用）：扫描、移动、排队中的自动整理、
    /// 撤销和核对记录、换授权、清理检查，都算。还没启动完也算。
    var isBusyForRestart: Bool {
        !isIdle || isUpdatingHistory || grantTransitionInProgress || isScanningCleanup
    }

    /// 等到空闲。返回是否在超时前变为空闲；测试用 `requireIdle` 在超时时直接报错。
    @discardableResult
    func waitUntilIdle(timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isIdle { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return isIdle
    }

    // MARK: 初始化

    init(
        repository: any Repository,
        access: any DirectoryAccessing = BookmarkDirectoryAccess(),
        homeAccess: (any DevRootAccessing)? = nil,
        thresholds: AppThresholds = .default,
        classifier: (any DocumentClassifying)? = nil,
        extractor: (any ContentExtracting)? = nil,
        settingsStore: any SettingsStoring = UserDefaultsSettingsStore(),
        watcher: (any DirectoryWatching)? = nil,
        loginItems: (any LoginItemManaging)? = nil,
        notifications: (any NotificationDelivering)? = nil,
        clock: any DateProviding = SystemDateProvider(),
        storageIssue: String? = nil,
        startupNotice: String? = nil,
        automaticallyBootstrap: Bool = true,
        mutator: (any FileSystemMutating)? = nil,
        cleanupScan: CleanupScanRun? = nil,
        archiveReader: FiledArchiveReader? = nil,
        isSystemBusy: @escaping @Sendable () -> Bool = { SystemLoad.isBusyNow() },
        bannerDismissDelay: Duration = .seconds(8),
        cancelFallbackDelay: Duration = .seconds(3),
        cancelFallbackWait: (@Sendable (Duration) async throws -> Void)? = nil,
        scanWait: (@Sendable (Duration) -> Void)? = nil,
        ownArchiveRefreshDelay: Duration = .seconds(2),
        ownArchiveRefreshWait: (@Sendable (Duration) async throws -> Void)? = nil,
        watchScanMinInterval: Duration = .seconds(10),
        watchScanWait: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        // archiveReader 只给测试注入（确认归档目录的读取不在主线程、没变化时不重复做）。
        self.archiveReader = archiveReader ?? .live()
        self.bannerDismissDelay = bannerDismissDelay
        self.cancelFallbackDelay = cancelFallbackDelay
        self.cancelFallbackWait = cancelFallbackWait
        self.scanWait = scanWait
        self.ownArchiveRefreshDelay = ownArchiveRefreshDelay
        self.ownArchiveRefreshWait = ownArchiveRefreshWait
        self.watchScanMinInterval = watchScanMinInterval
        self.watchScanWait = watchScanWait
        self.storageIssue = storageIssue
        self.startupNotice = startupNotice
        self.bootstrapsAutomatically = automaticallyBootstrap
        self.clock = clock
        // cleanupScan 只给测试注入（例如让扫描卡住，验证取消和优先级）。
        self.cleanupScan = cleanupScan
        self.isSystemBusy = isSystemBusy
        self.repository = repository
        self.access = access
        self.homeAccess = homeAccess ?? (RuntimeEnvironment.isIsolated ? NeverHomeDevRootAccess() : BookmarkDevRootAccess())
        self.thresholds = thresholds
        self.settingsStore = settingsStore
        self.scanner = DirectoryScanner(thresholds: thresholds)
        self.suggester = RuleBasedSuggester(thresholds: thresholds)
        // 列表的抑制判断与到期检查必须用同一个时钟：注入固定时钟的测试才能确定「保留期刚过」这种状态。
        self.composer = ReviewComposer(thresholds: thresholds, clock: clock)
        // mutator 只给测试注入（例如放慢每次移动，验证「停止」「暂停」能在批次之间生效）。
        self.executor = OperationExecutor(
            repository: repository,
            mutator: mutator ?? POSIXFileSystemMutator(),
            access: access,
            thresholds: thresholds
        )
        self.reconciliation = ReconciliationService(repository: repository, access: access)
        self.restoreService = RestoreService(
            repository: repository,
            access: access,
            executor: executor
        )
        let resolvedClassifier = classifier ?? ClassifierFactory.make()
        self.classifierCoordinator = ClassificationCoordinator(
            repository: repository,
            classifier: resolvedClassifier,
            extractor: extractor ?? DocumentTextExtractor(),
            access: access,
            thresholds: thresholds
        )
        self.settings = settingsStore.load()

        self.watcher = watcher ?? FSEventsDirectoryWatcher()
        self.loginItems = loginItems ?? SystemLoginItemManager()
        self.notifications = notifications ?? SystemNotificationDeliverer()
        self.dueChecker = DueChecker(clock: clock)
        self.digestThrottle = DigestThrottle(clock: clock)
        // 自动整理使用同一时钟与阈值，保证"缓冲期"语义一致。
        self.autoSorter = AutoSorter(thresholds: thresholds, clock: clock)

        // 以设置里的实际登录项状态为准，避免显示与实际不符。
        if self.settings.launchAtLoginEnabled != self.loginItems.isEnabled {
            self.settings.launchAtLoginEnabled = self.loginItems.isEnabled
            settingsStore.save(self.settings)
        }

        if automaticallyBootstrap {
            Task { await bootstrap() }
        }
    }

    /// 启动流程：读取授权、核对未完成操作、加载历史。
    func bootstrap() async {
        let snapshot = await repository.snapshot()
        if grant == nil {
            // 取最近一次授权的目录，不是列表里的第一个：用户换过目录后旧授权仍留在列表里，
            // 取第一个会在重启后悄悄回到旧目录，并在那里自动整理。
            // 按 lastVerifiedAt 而不是 createdAt：同一目录重新授权会沿用原来的创建时间，
            // 按创建时间选，A → B → 再选 A 之后重启会回到 B。已移除的授权不选。
            grant = snapshot.grants
                .filter { $0.status != .removed }
                .max { ($0.lastVerifiedAt ?? $0.createdAt) < ($1.lastVerifiedAt ?? $1.createdAt) }
        }
        settings = settingsStore.load()
        if let grant, let savedBatch = settings.lastMoveBatch, savedBatch.grantID == grant.id {
            lastMoveBatchPlanIDs = savedBatch.planIDs
        } else {
            lastMoveBatchPlanIDs.removeAll()
        }
        // 只能查看时什么都不动：记录还在（只是这次不能写），「始终忽略」等决定也都在，不该当成记录丢了。
        // 同意清掉之后要用户重新走一遍询问，而且它单独存在设置里，会留到下一次正常启动。
        // 自动整理本来就因为 storageIssue 走不动（见 startScan 与 makePlan），这里不用为安全做什么。
        if storageIssue == nil {
            if startupNotice != nil {
                // 整理记录丢了（状态文件无法读取）：「始终忽略」等决定也跟着没了。
                // 这时继续按原来的同意自动整理，会在没有预览的情况下搬走用户保护过的文件。再问一次。
                resetAutoSortConsent()
            } else if let grant, grant.status != .removed {
                adoptLegacyAutoSortChoice(for: grant.displayPath)
            } else if settings.autoSortDecided, settings.autoSortConsentPath == nil {
                // 旧设置里只有无目录的「已选择」，而启动时又没有任何可用授权：
                // 清掉它，免得之后首次授权某个目录时跳过预览直接整理。
                resetAutoSortConsent()
            }
        }
        // 上次访问失败（外接盘没插、权限一时失效）不应让目录永久停用：启动时再试一次。
        await retryAccessIfNeeded()

        // 外接盘重新挂载后设备号可能变了：先认出「还是同一个文件夹」，把记录里的旧设备号
        // 换成新的，再核对未完成的操作。否则每条旧记录都会被判成「已被替换」，恢复全部失效。
        await reconcileVolumeIdentityIfNeeded()

        // 先核对上次中断的计划，不能让用户看到"成功"的假象。
        let reconciliationReport = await reconciliation.reconcilePendingWork()
        await refreshFromRepository()

        // 补做到期检查：应用未运行期间到期的提醒在这里处理。
        await refreshDueItems()
        await refreshAutoSortPreview()

        if let storageIssue {
            banner = Banner(level: .error, text: storageIssue)
        } else if reconciliationReport.writeFailed {
            banner = Banner(
                level: .error,
                text: String(localized: "上次整理的核对结果未能保存。重新打开 Tidy Mac 后会再次核对。")
            )
        } else if let startupNotice {
            banner = Banner(level: .warning, text: startupNotice)
        } else if pendingReconciliationCount > 0 {
            banner = Banner(
                level: .warning,
                text: String(localized: "有 \(pendingReconciliationCount) 项上次未完成的操作需要核对，请查看记录。")
            )
        }
        isBootstrapped = true
        let waiters = bootstrapWaiters
        bootstrapWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        // 启动依赖完成后再恢复监视，避免 delegate 通知早于订阅或授权加载。
        await refreshClassifierAvailability()
        await startMaintenance()
        if grant?.status == .active, !settings.isPaused {
            startScan()
        }
    }


    // MARK: 授权

    /// 用户通过系统目录选择器或应用内个人文件夹选择器授权。
    ///
    /// 只有 `NSOpenPanel.runModal()` 返回 `.OK` 或在已授权的个人文件夹会话内选定目录才会走到这里，
    /// 也就是说授权必然来自一次真实的目录选择。代码中没有任何自动授权路径。
    @discardableResult
    func authorize(url: URL) async -> Bool {
        guard !isUpdatingHistory else { return false }
        await acquireGrantTransition()
        defer { releaseGrantTransition() }
        guard !isUpdatingHistory else { return false }
        return await performAuthorize(url: url)
    }

    /// 在已授权的个人文件夹（~）会话内为其中的子文件夹创建普通授权。
    ///
    /// 严格校验目标位于 ~ 之内、路径上没有符号链接与 `..`、不是排除位置；失败返回 false，
    /// 不会改动现有授权，由调用方退回系统选择窗口。
    @discardableResult
    func authorizeInsideHome(url: URL) async -> Bool {
        guard !isUpdatingHistory else { return false }
        guard let homeSession = homeAccess.beginHome() else { return false }
        defer { homeSession.end() }
        guard let validated = OrganizeFolderRules.validatedFolderInsideHome(url, home: homeSession.url) else {
            return false
        }
        return await authorize(url: validated)
    }

    private func performAuthorize(
        url: URL,
        startsMaintenance: Bool = true,
        onOwnScanAbort: ((_ beforeAbort: Int, _ afterAbort: Int) -> Void)? = nil
    ) async -> Bool {
        let previousGrantID = grant?.id
        do {
            let generationBeforeAbort = scanGeneration
            abortScan()
            onOwnScanAbort?(generationBeforeAbort, scanGeneration)
            rescanRequested = false
            cancelPendingWatchScan()
            // 旧目录上可能还有整理在跑：先让整条自动整理链路或当前批次停下，再换授权。
            requestAutoSortStop()
            batchRestoreStop.set()
            executor.stopFlag.set()
            if isExecuting || inFlightAutoSortChains > 0 {
                await waitForExecutionToFinish()
            }
            let fresh = try BookmarkDirectoryAccess().makeGrant(for: url, clock: SystemDateProvider())

            // 同一目录重新授权：沿用原来的授权 ID 与创建时间，文件记录、忽略／保留决策
            // 和操作历史才不会断开。以前每次都生成新 ID，重新授权等于把这些全部孤立。
            //
            // 先按文件夹身份找（卷 UUID + inode），再按路径找：文件夹被改名、所在卷被改名之后，
            // 书签会过期、用户要重新选择，而路径已经变了。只按路径找会让历史、恢复入口和
            // 「保留／稍后」全部消失在旧路径下，界面还说「还没有整理记录」。
            let known = await repository.snapshot()
            let identityMatch = known.grants
                .filter { Self.sameFolder($0, as: fresh) }
                .max { ($0.lastVerifiedAt ?? $0.createdAt) < ($1.lastVerifiedAt ?? $1.createdAt) }
            let pathRows = known.grants.filter { $0.displayPath == fresh.displayPath }
            // 同一个路径上换成了另一个文件夹（删掉或改名后重建、换了另一块同名的盘）：
            // 只和同意对应的那一行比较，避免以前留作历史的旧行让每次重新授权都清掉同意。
            let pathHoldsAnotherFolder = Self.pathHoldsDifferentFolder(
                fresh: fresh,
                currentGrant: grant,
                knownGrants: known.grants
            )
            // 路径相同时优先用身份对得上的那一行；都对不上（老授权没记身份）就用最近验证过的那行。
            let existingRow = identityMatch ?? pathRows
                .filter { !Self.isDifferentFolder($0, from: fresh) }
                .max { ($0.lastVerifiedAt ?? $0.createdAt) < ($1.lastVerifiedAt ?? $1.createdAt) }
            // 自动整理的同意只对做选择时的那个目录有效。换了目录、移除后重新添加
            // （移除时已清掉同意）都要重新询问并先预览：否则新目录的全部积压
            // 会在没有预览的情况下被立刻搬走。旧版无目录同意只在启动时认领，不在这里认领。
            // 路径没变但已经是另一个文件夹时同样要清掉：那个同意不是给这个文件夹的。
            if settings.autoSortConsentPath != fresh.displayPath || pathHoldsAnotherFolder {
                resetAutoSortConsent()
            }
            let newGrant: DirectoryGrant
            if let existing = existingRow {
                newGrant = DirectoryGrant(
                    id: existing.id,
                    bookmark: fresh.bookmark,
                    displayPath: fresh.displayPath,
                    rootIdentity: fresh.rootIdentity,
                    createdAt: existing.createdAt,
                    lastVerifiedAt: fresh.lastVerifiedAt,
                    status: .active,
                    folderLanguage: existing.folderLanguage,
                    // 卷没有 UUID 时不要抹掉已经存下的那个。
                    volumeUUID: fresh.volumeUUID ?? existing.volumeUUID
                )
            } else {
                var created = fresh
                created.folderLanguage = FolderNaming.detect(
                    in: url,
                    fallback: .forInterfaceLanguage()
                ).language
                newGrant = created
            }

            // 换目录会作废所有在途分析。
            invalidateAnalysis()

            // 审计：每次授权都留一条记录，便于事后核对授权范围。
            AuthorizationAudit.record(
                path: url.path,
                bundleID: Bundle.main.bundleIdentifier ?? "unknown",
                appWasActive: NSApplication.shared.isActive
            )

            // 沿用旧授权时，设备号可能已经变了（盘重新插过才来重新授权）：先把记录里的旧设备号换掉。
            // 只写新的根身份会让之后的核对以为「设备号没变」，旧记录就再也对不上了。
            if let existing = existingRow, let stored = existing.rootIdentity, let current = fresh.rootIdentity,
               let remap = VolumeIdentity.remap(
                   stored: stored, storedVolume: existing.volumeUUID,
                   current: current, currentVolume: fresh.volumeUUID
               ) {
                _ = try await repository.remapDeviceID(grantID: existing.id, from: remap.from, to: remap.to)
            }
            try await repository.upsertGrant(newGrant)
            grant = newGrant
            // 新授权、新书签：重新按现在的磁盘核对卷身份。
            volumeIdentityMismatch = false
            volumeIdentityMismatchBannerID = nil
            unavailableGrantBannerID = nil
            lastCompletedScanGrantID = nil
            scanCancelledAt = nil
            autoSortPreviewGeneration += 1
            activeEnablePreview = nil
            autoSortPreview = .empty
            topLevelFolders = []
            // 换了目录：上一批「刚刚搬去了哪」和「上次整理了几个」都是旧目录的事，
            // 留着会让「文件去哪了」把旧目录的相对路径拼到新目录上，报一堆假的「文件已不在」。
            // 同一个文件夹重新授权则保留：那还是同一批文件。
            if previousGrantID != newGrant.id {
                cancelPendingWatchScan(resetCooldown: true)
                lastMoveBatch = nil
                lastMoveBatchPlanIDs.removeAll()
                if settings.lastMoveBatch != nil {
                    updateSettings { $0.lastMoveBatch = nil }
                }
                lastAutoSortSummary = nil
                // 新目录的失败记忆与卷结论不沿用旧目录的。
                failedAutoSortVersions.removeAll()
                failedReclassifyVersions.removeAll()
                unsupportedVolumeGrantID = nil
            }
            // 换目录后旧访问权必须释放，否则会一直占着上一份授权。
            uiAccess?.end()
            uiAccess = nil
            banner = Banner(level: .info, text: String(localized: "已授权：\(url.path)"))

            // 不再清空建议与决策：整理列表按授权目录过滤，旧目录的文件不会混进来；
            // 而「始终忽略」是用户的意图，清掉它会让自动整理去搬用户明确保护的文件。
            await refreshFromRepository()
            // 新目录：重新建立监视与到期上下文。
            if startsMaintenance {
                await startMaintenance()
            }
            return true
        } catch {
            banner = Banner(level: .error, text: String(localized: "无法保存对该目录的访问权限，请重新选择。"))
            return false
        }
    }

    /// 两个授权是否指向同一个文件夹：卷 UUID 与根 inode 都相同。
    ///
    /// 不用路径：文件夹改名、所在卷改名之后路径就变了，但它还是同一个文件夹。
    /// 卷 UUID 缺失时（老授权没存过、或卷本身没有 UUID），不同卷重新挂载后设备号可能被复用，
    /// 而卷根的 inode 总是 2；因此还必须路径相同，或旧授权的非空书签能解析到新选的这个文件夹。
    static func sameFolder(_ grant: DirectoryGrant, as fresh: DirectoryGrant) -> Bool {
        guard let a = grant.rootIdentity, let b = fresh.rootIdentity, a.fileID == b.fileID else { return false }
        switch (grant.volumeUUID, fresh.volumeUUID) {
        case let (stored?, current?): return stored == current
        // 缺少卷 UUID：只靠 inode + 设备号会在另一块盘复用设备号时误认旧授权。
        case (nil, _), (_, nil):
            guard a.deviceID == b.deviceID else { return false }
            if grant.displayPath == fresh.displayPath { return true }
            return bookmarkPointsToPath(grant.bookmark, path: fresh.displayPath)
        }
    }

    /// 非空书签（用 `.withoutUI` 和 `.withoutMounting` 解析）指向的 URL（允许过期）。
    private static func resolveStaleBookmarkURL(_ bookmark: Data) -> URL? {
        guard !bookmark.isEmpty else { return nil }
        var isStale = false
        return try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    /// 非空书签（用 `.withoutUI` 和 `.withoutMounting` 解析）是否指向指定路径。
    /// 仅用于缺少卷 UUID 时的身份确认，不发起安全作用域访问、不挂载卷、不弹窗。
    private static func bookmarkPointsToPath(_ bookmark: Data, path: String) -> Bool {
        guard let resolved = resolveStaleBookmarkURL(bookmark) else { return false }
        let resolvedPath = resolved.standardizedFileURL.resolvingSymlinksInPath().path
        let targetPath = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return resolvedPath == targetPath
    }

    /// 同一路径上是否换成了另一个文件夹：只和同意对应的那一行比较。
    /// 当前授权就在这个路径时比当前授权，否则比这个路径上最近验证过的那一行。
    static func pathHoldsDifferentFolder(
        fresh: DirectoryGrant,
        currentGrant: DirectoryGrant?,
        knownGrants: [DirectoryGrant]
    ) -> Bool {
        let reference: DirectoryGrant?
        if let currentGrant, currentGrant.displayPath == fresh.displayPath {
            reference = currentGrant
        } else {
            reference = knownGrants
                .filter { $0.displayPath == fresh.displayPath }
                .max { ($0.lastVerifiedAt ?? $0.createdAt) < ($1.lastVerifiedAt ?? $1.createdAt) }
        }
        guard let reference else { return false }
        return isDifferentFolder(reference, from: fresh)
    }

    /// 同一个路径上已经是另一个文件夹（身份都已知且对不上）。
    ///
    /// 只在两边的身份都读得到时才下这个结论：读不到身份的老授权不能凭空判成「另一个文件夹」，
    /// 那会把同一个文件夹的历史错误地断开。
    static func isDifferentFolder(_ grant: DirectoryGrant, from fresh: DirectoryGrant) -> Bool {
        guard let a = grant.rootIdentity, let b = fresh.rootIdentity else { return false }
        if sameFolder(grant, as: fresh) { return false }
        // 卷 UUID 已知且不同：明确是另一块盘。
        if let stored = grant.volumeUUID, let current = fresh.volumeUUID, stored != current { return true }
        // 卷 UUID 相同或未知：inode 不同才是另一个文件夹。
        return a.fileID != b.fileID
    }

    func removeGrant() async {
        guard !isUpdatingHistory else { return }
        await acquireGrantTransition()
        defer { releaseGrantTransition() }
        guard !isUpdatingHistory, grant != nil else { return }
        abortScan()
        rescanRequested = false
        cancelPendingWatchScan(resetCooldown: true)
        invalidateAnalysis()
        watcher.stop()
        ownArchiveRefreshTask?.cancel()
        ownArchiveRefreshTask = nil
        isOwnArchiveRefreshScheduled = false
        // 自动整理的同意随授权一起撤回；在等待在途整理退出前先清掉，
        // 避免前一步刚停下、紧接着的重评估又以为同意仍在而搬动文件。
        resetAutoSortConsent()
        // 在途的整理先停下：以前移除授权后，剩下的类别批次或重评估照样在移动文件。
        requestAutoSortStop()
        batchRestoreStop.set()
        executor.stopFlag.set()
        if isExecuting || inFlightAutoSortChains > 0 {
            await waitForExecutionToFinish()
        }
        dueItems = []
        uiAccess?.end()
        uiAccess = nil
        // 本应用一次只整理一个目录：移除时把所有授权都作废。只作废当前这个的话，
        // 之前换目录留下的旧授权会在下次启动时被选中，悄悄回到旧目录并在那里自动整理。
        //
        // 作废而不是删除：保留路径与 ID（清掉书签，之后无法再访问），同一目录再次添加时沿用原 ID，
        // 用户的「始终忽略」和整理记录才接得上。以前直接删除，重新添加后这些全部失效。
        var saveFailed = false
        let beforeSnapshot = await repository.snapshot()
        for known in beforeSnapshot.grants where known.status != .removed {
            var retired = known
            retired.status = .removed
            retired.bookmark = Data()
            do {
                try await repository.upsertGrant(retired)
            } catch {
                saveFailed = true
            }
        }
        self.grant = nil
        // 兜底：避免恢复路径或其他异步入口在置空前重新启动目录监视。
        watcher.stop()
        hasRetiredGrants = true
        hasRecordsInOtherGrants = false
        hasRecordsOutsideCurrentGrant = !beforeSnapshot.records.isEmpty
        hasAnyOperationHistory = !beforeSnapshot.records.isEmpty || !beforeSnapshot.plans.isEmpty
        lastScanFinishedAt = nil
        lastCompletedScanGrantID = nil
        autoSortPreviewGeneration += 1
        activeEnablePreview = nil
        autoSortPreview = .empty
        topLevelFolders = []
        reviewItems = []
        records = []
        restoreCandidates = []
        // 「刚刚搬去了哪」和「上次整理了几个」都属于刚被移除的那个目录，留着会指向不存在的位置。
        lastMoveBatch = nil
        lastMoveBatchPlanIDs.removeAll()
        if settings.lastMoveBatch != nil {
            updateSettings { $0.lastMoveBatch = nil }
        }
        lastAutoSortSummary = nil
        failedAutoSortVersions.removeAll()
        failedReclassifyVersions.removeAll()
        unsupportedVolumeGrantID = nil
        unavailableGrantBannerID = nil
        if saveFailed {
            banner = Banner(
                level: .error,
                text: String(localized: "已暂时停用这个目录，但没能保存移除状态。重新打开 Tidy Mac 后可能会再次授权，届时请再移除一次。")
            )
        } else {
            banner = Banner(level: .info, text: String(localized: "已移除目录授权。文件没有移动或删除；整理记录已保留，重新选择同一目录后会再显示。"))
        }
    }

    // MARK: 扫描

    /// 用户点「取消」：记下这次扫描没有完成，界面不能再把旧结果当成「已经检查过」。
    func cancelScan() {
        let shouldDeferWatchRescan = isScanning && watchRescanPending
        if isScanning {
            lastScanIssue = .cancelled
            scanCancelledAt = clock.now
        }
        abortScan()
        if shouldDeferWatchRescan {
            rescanRequested = false
            watchRescanPending = false
            scheduleWatchScan(after: Self.cancelledScanWatchRescanDelay)
        }
    }

    /// 内部使用（换授权、移除授权、暂停）：作废在途扫描，但不算「扫描被取消」。
    private func abortScan() {
        scanTask?.cancel()
        scanGeneration += 1
        isScanning = false
    }

    /// 界面上的「扫描／重新检查」按钮与 ⌘R 是否可用。
    /// 只读模式下 `startScan()` 会直接返回，不能给用户一个点了没反应的按钮。
    var canStartScan: Bool {
        guard let grant, grant.status != .removed else { return false }
        return storageIssue == nil && !isScanning && !isExecuting && !settings.isPaused
    }

    func startScan(userInitiated: Bool = false, allowHomeRecovery: Bool = true) {
        guard var grant, grant.status != .removed else {
            banner = Banner(level: .info, text: String(localized: "先选择一个下载目录。"))
            return
        }
        // 只能查看时不要扫：扫描要把结果写回记录，只读的仓储每次都会写失败，
        // 失败提示会盖掉「只能查看，请更新」的说明，而定时检查每分钟又会再扫一次。
        // 启动、定时检查、目录事件、回到前台和开启前预览都从这里进来，一并挡住。
        guard storageIssue == nil else { return }
        // 卷身份没换成功：按旧设备号扫描会把每个文件当成「另一个文件」，忽略与恢复全部失效。
        // 先记下扫描失败，界面才不会继续显示「没有需要处理的项目」。
        // 自动触发时不重试也不重复弹提示；用户亲手点「重新检查」时允许再试一次换算。
        if volumeIdentityMismatch {
            lastScanIssue = .failed
            guard userInitiated, !grantTransitionInProgress, !isUpdatingHistory,
                  !isScanning, !isExecuting, !settings.isPaused else { return }
            volumeIdentityMismatch = false
        }
        guard !grantTransitionInProgress, !isUpdatingHistory, !isScanning, !isExecuting, !settings.isPaused else { return }
        // 访问曾经失败的目录：先试一次能否重新访问。以前失败一次就永久停用，
        // 而目录监视还在不停触发扫描、每次都失败。
        if grant.status != .active {
            guard reactivateGrantIfAccessible() else { return }
            guard let refreshed = self.grant else { return }
            grant = refreshed
        }
        // 这次扫描会看到最新状态，之前积压的「请补扫」请求就算兑现了。
        rescanRequested = false
        watchRescanPending = false

        // 新扫描作废所有在途分析结果。
        invalidateAnalysis()

        scanGeneration += 1
        let generation = scanGeneration
        let startEpoch = mutationEpoch
        isScanning = true
        lastScanIssue = nil
        scanCancelledAt = nil
        scansStarted += 1
        scanProgress = 0
        let startedAt = Date()

        let snapshotFiles = reviewItems.map(\.file)
        let rules = preferenceRules

        scanTask = Task { [weak self] in
            guard let self else { return }
            // 无论正常结束、被取消还是出错，都要记一次「结束」。
            defer { self.scansCompleted += 1 }
            do {
                let result = try await self.performScan(
                    grant: grant,
                    existingHint: snapshotFiles,
                    rules: rules,
                    generation: generation,
                    startEpoch: startEpoch
                )
                guard !Task.isCancelled else { return }

                // 过期结果不能覆盖新扫描。
                guard generation == self.scanGeneration else { return }

                if !result.discarded {
                    self.lastScan = ScanSummary(
                        startedAt: startedAt,
                        finishedAt: Date(),
                        listedFiles: result.listed,
                        addedRecords: result.added,
                        updatedRecords: result.updated,
                        skipped: result.skipped,
                        wasCancelled: result.cancelled
                    )
                    if !result.cancelled {
                        self.topLevelFolders = result.folders
                    } else {
                        self.lastScanIssue = .cancelled
                    }
                } else if self.volumeIdentityMismatch {
                    // 卷身份核对没存进去：这次没有检查目录，不能继续显示「没有需要处理的项目」。
                    self.lastScanIssue = .failed
                }
                self.isScanning = false
                await self.refreshFromRepository()

                // 规则建议已展示，再异步补充模型建议。不阻塞扫描界面。
                self.startContentAnalysisIfNeeded()
                // 扫描可能让某些决策失效或到期，同步刷新到期清单。
                await self.refreshDueItems()
                // 自动整理放在最后：先让用户看到文件，再按类型归位。
                do {
                    self.inFlightAutoSortChains += 1
                    defer { self.inFlightAutoSortChains -= 1 }
                    var movedPlans = await self.runAutoSortIfNeeded(publish: false)
                    // 再纠正已归档文件里的明确错误（例如旧的密码导出卡在「文档」）。
                    // 顺序放在新文件整理之后：先把新文件归位，再看已有的是否放错。
                    if let currentGrant = self.grant, currentGrant.id == grant.id {
                        movedPlans.append(contentsOf: await self.reclassifyFiledFilesIfNeeded(grant: currentGrant))
                    }
                    // 两步合起来发一次：避免纠正那一批把第一步的提示和「刚刚搬去了哪」盖掉。
                    self.publishMoves(plans: movedPlans, origin: .autoSort)
                }

                guard !Task.isCancelled, generation == self.scanGeneration, self.grant?.id == grant.id else { return }
                if !result.cancelled && !result.discarded {
                    self.lastScanFinishedAt = self.clock.now
                    self.lastCompletedScanGrantID = grant.id
                    if self.banner?.level == .info, self.banner?.text.hasPrefix(String(localized: "已授权：\("")")) == true {
                        self.banner = nil
                    }
                }
                await self.refreshAutoSortPreview()
                // 扫描或整理期间到来的目录事件不再丢弃：结束后补扫一次。
                self.runPendingRescanIfNeeded()
            } catch let error as DirectoryAccessError {
                guard generation == self.scanGeneration else { return }
                self.isScanning = false
                if allowHomeRecovery {
                    var expectedGeneration = generation
                    let recovered = await self.performRecoverGrantFromHome { beforeAbort, afterAbort in
                        // 改名分支里的 performAuthorize 会自己调用 abortScan；只有这次自增不算外部取消。
                        if beforeAbort == expectedGeneration {
                            expectedGeneration = afterAbort
                        }
                    }
                    if recovered {
                        guard self.grant?.status == .active, !self.settings.isPaused, !self.isScanning else { return }
                        self.startScan(userInitiated: userInitiated, allowHomeRecovery: false)
                        return
                    }
                    guard self.scanGeneration == expectedGeneration,
                          self.grant?.id == grant.id,
                          self.grant?.status != .removed else { return }
                    await self.markGrantUnavailable(error)
                    return
                }
                guard generation == self.scanGeneration else { return }
                await self.markGrantUnavailable(error)
            } catch {
                guard generation == self.scanGeneration else { return }
                self.isScanning = false
                self.lastScanIssue = .failed
                self.banner = Banner(level: .error, text: String(localized: "扫描失败：\(error.localizedDescription)"))
            }
        }
    }

    private struct ScanResult {
        var listed: Int
        var added: Int
        var updated: Int
        var skipped: [SkippedItem]
        var folders: [TopLevelFolder] = []
        var cancelled: Bool
        /// 扫描期间发生了文件移动，结果已作废（不是用户取消）：不应覆盖上一次的扫描摘要。
        var discarded = false
    }

    private func performScan(
        grant: DirectoryGrant,
        existingHint: [FileRecord],
        rules: [PreferenceRule],
        generation: Int,
        startEpoch: Int
    ) async throws -> ScanResult {
        // 外接盘重新挂载后设备号可能变了：先把记录里的旧设备号换成新的，再合并这次扫描结果。
        // 否则每个文件都会被当成「另一个文件」，拿到新记录 ID，「始终忽略」「不自动整理」全部失效。
        // 换不进去（存储问题）时这一轮不扫描，也不自动整理。
        guard await reconcileVolumeIdentityIfNeeded() else {
            return ScanResult(listed: 0, added: 0, updated: 0, skipped: [], cancelled: false, discarded: true)
        }
        let grantAccess = try access.beginAccess(grant: grant)
        defer { grantAccess.end() }

        let snapshot = await repository.snapshot()
        let existing = snapshot.files.filter { $0.grantID == grant.id }

        // 扫描器含同步文件 IO 与稳定性等待，不能继承 AppModel 的 MainActor。
        let scanner = self.scanner
        let root = grantAccess.rootURL
        var options = ScanOptions.defaultOptions(thresholds)
        if let scanWait { options.wait = scanWait }
        let scanOptions = options
        // 在分离任务之外创建回调：在里面写 [weak self] 会与外层隐式的强引用冲突（编译器警告）。
        let reportProgress: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.scanProgress = count
            }
        }
        let work = Task.detached {
            try scanner.scan(
                root: root,
                grantID: grant.id,
                existing: existing,
                options: scanOptions,
                progress: reportProgress,
                isCancelled: { Task.isCancelled }
            )
        }
        let output = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }

        try Task.checkCancellation()
        guard generation == scanGeneration else { throw CancellationError() }

        guard !output.wasCancelled else {
            return ScanResult(listed: 0, added: 0, updated: 0, skipped: output.skipped, cancelled: true)
        }

        // 扫描期间发生了文件移动（手动／自动整理、恢复）：这份目录快照已经过期。
        // 若照常写入，刚被整理走的文件会被「复活」为在原位。丢弃它，稍后重扫。
        guard startEpoch == mutationEpoch else {
            rescanRequested = true
            return ScanResult(listed: 0, added: 0, updated: 0, skipped: [], cancelled: true, discarded: true)
        }

        // 用户把文件从分类目录手动拿回了顶层（同一个文件，身份相同）：这是明确的意图，
        // 记为「不自动整理」，否则一过等待时间自动整理又会把它搬走；不影响手动归档。
        //
        // 按文件身份认，不按路径：以前只有「放回原名、原位置」才认得出，拿回来时改了名、
        // 或者那条索引记录已被别的同名文件替换，文件就又会被搬走。
        let returned = Self.filesReturnedToTopLevel(
            discovered: output.records,
            existing: existing,
            records: snapshot.records.filter { $0.grantID == grant.id },
            decisions: snapshot.decisions
        )
        var heldIdentities = ReviewComposer.noAutoSortIdentities(in: snapshot.decisions)
        for record in returned where heldIdentities.insert(record.version.identity).inserted {
            allowedAutoSortIdentities.remove(record.version.identity)
            try? await repository.saveDecision(UserDecision(
                fileID: record.id,
                fileVersion: record.version,
                kind: .noAutoSort,
                expiresAt: nil,
                createdAt: Date()
            ))
        }

        let previousIDs = Set(existing.map(\.id))
        let discoveredPaths = Set(output.records.map(\.relativePath))
        let vanished = existing
            .filter { $0.isPresentAtSource && !discoveredPaths.contains($0.relativePath) }
            .map(\.id)

        // 目录没有任何变化时（每个文件都还在原位、身份与版本都没变，也没有文件消失），
        // 整份状态一个字都不用改：以前每次扫描（回到前台、唤醒、每 30 分钟、每个目录事件）
        // 都要把全部记录、建议、决策重新编码并 fsync 两次，状态文件越大越费。
        // 有任何一点不确定就照旧写入，宁可多写一次，也不能漏掉新文件、改过的文件或到期判断。
        let existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nothingChanged = vanished.isEmpty && returned.isEmpty && output.records.allSatisfy { record in
            guard let old = existingByID[record.id] else { return false }
            return old.isPresentAtSource && !old.isArchived
                && old.version.matches(record.version)
                && old.relativePath == record.relativePath
                && old.contentTypeIdentifier == record.contentTypeIdentifier
        }
        if !nothingChanged {
            try await repository.applyScanResult(
                grantID: grant.id,
                discovered: output.records,
                vanishedFileIDs: vanished
            )
        }

        let added = output.records.filter { !previousIDs.contains($0.id) }.count
        let updated = output.records.count - added

        // 生成建议：只有超过缓冲期或被手动整理的文件才进入清单。
        // 手动扫描允许查看近期文件，但界面会标注"刚发现"。
        //
        // 已经有同版本的活动模型建议、而这次规则仍然只能说「需要你判断」时不要重建：
        // 否则每次扫描都会把模型给好的类别换成 needsReview（列表先退回「需要你判断」，
        // 再被缓存里的模型结果一条条改回来），并且每个文件都要整文件重写一次状态。
        // 偏好与设置变化走 `regenerateRulesOnly`，那里会主动丢弃模型建议。
        var modelSuggestionsByFile: [UUID: Suggestion] = [:]
        var activeSuggestionsByFile: [UUID: [Suggestion]] = [:]
        for suggestion in snapshot.suggestions where suggestion.status == .active {
            activeSuggestionsByFile[suggestion.fileID, default: []].append(suggestion)
            if suggestion.source == .model {
                modelSuggestionsByFile[suggestion.fileID] = suggestion
            }
        }
        var suggestions: [Suggestion] = []
        for record in output.records {
            guard let suggestion = suggester.suggestion(
                for: RuleBasedSuggester.Context(file: record, preferenceRules: rules)
            ) else { continue }
            if suggestion.kind == .needsReview,
               let model = modelSuggestionsByFile[record.id],
               model.fileVersion.matches(record.version) {
                continue
            }
            // 同版本、同结论、同来源、同依据的活动建议已经有了：不必再写一条一模一样、
            // 只是换了 UUID 和创建时间的新建议（那会让每次扫描都重写一遍状态文件）。
            if activeSuggestionsByFile[record.id]?.contains(where: { active in
                active.fileVersion.matches(suggestion.fileVersion)
                    && active.kind == suggestion.kind
                    && active.source == suggestion.source
                    && active.rationale == suggestion.rationale
            }) == true {
                continue
            }
            suggestions.append(suggestion)
        }
        try await repository.saveSuggestions(suggestions)

        return ScanResult(
            listed: output.listedFiles,
            added: added,
            updated: updated,
            skipped: output.skipped,
            folders: output.folders,
            cancelled: false
        )
    }

    /// 曾经访问失败（书签暂时解析不了、外接盘没插、权限一时失效）的授权，再试一次。
    /// 能访问就恢复为有效，并保存；不能访问就保持原状，不弹提示。
    @discardableResult
    private func reactivateGrantIfAccessible() -> Bool {
        guard var grant, grant.status == .stale || grant.status == .denied else {
            return self.grant?.status == .active
        }
        guard let probe = try? access.beginAccess(grant: grant) else { return false }
        probe.end()
        grant.status = .active
        grant.lastVerifiedAt = Date()
        self.grant = grant
        clearUnavailableGrantBanner()
        let repository = self.repository
        Task { try? await repository.upsertGrant(grant) }
        return true
    }

    /// 授权过期时，先尝试用个人文件夹（~）的授权自动恢复同一文件夹的书签。
    ///
    /// - 路径没变：原地换上新书签和 `.active` 状态，保留 ID、创建时间、语言和自动整理同意，不弹提示。
    /// - 路径变了（改名或移动，仍在 ~ 里）：走重新授权流程（按规则清掉自动整理同意），提示新路径。
    /// - 已移除、没记过身份、身份对不上、在 ~ 外面或排除位置、新书签打不开、存盘失败：一律不恢复。
    @discardableResult
    func recoverGrantFromHome() async -> Bool {
        await performRecoverGrantFromHome()
    }

    private func performRecoverGrantFromHome(
        onOwnScanAbort: ((_ beforeAbort: Int, _ afterAbort: Int) -> Void)? = nil
    ) async -> Bool {
        guard storageIssue == nil,
              let currentGrant = grant,
              currentGrant.status != .removed,
              currentGrant.rootIdentity != nil,
              !grantTransitionInProgress,
              !isExecuting,
              inFlightAutoSortChains == 0,
              !isUpdatingHistory
        else { return false }

        grantTransitionInProgress = true
        defer { releaseGrantTransition() }

        guard let homeSession = homeAccess.beginHome() else { return false }
        defer { homeSession.end() }

        var candidates: [URL] = [URL(fileURLWithPath: currentGrant.displayPath, isDirectory: true)]
        if let staleURL = Self.resolveStaleBookmarkURL(currentGrant.bookmark) {
            candidates.append(staleURL)
        }

        var matchedURL: URL?
        for candidate in candidates {
            guard let validated = OrganizeFolderRules.validatedFolderInsideHome(candidate, home: homeSession.url),
                  let identity = try? FileInspection.version(at: validated).identity
            else { continue }
            let volumeUUID = FileInspection.volumeUUID(at: validated)
            let probe = DirectoryGrant(
                id: currentGrant.id,
                bookmark: Data(),
                displayPath: validated.path,
                rootIdentity: identity,
                createdAt: currentGrant.createdAt,
                lastVerifiedAt: clock.now,
                status: .active,
                folderLanguage: currentGrant.folderLanguage,
                volumeUUID: volumeUUID
            )
            if Self.sameFolder(currentGrant, as: probe) {
                matchedURL = validated
                break
            }
        }
        guard let matchedURL else { return false }

        let samePath = OrganizeFolderRules.normalizedPathForComparison(matchedURL.path)
            == OrganizeFolderRules.normalizedPathForComparison(currentGrant.displayPath)

        if samePath {
            guard let fresh = try? BookmarkDirectoryAccess().makeGrant(for: matchedURL, clock: clock) else {
                return false
            }
            let recovered = DirectoryGrant(
                id: currentGrant.id,
                bookmark: fresh.bookmark,
                displayPath: currentGrant.displayPath,
                rootIdentity: fresh.rootIdentity ?? currentGrant.rootIdentity,
                createdAt: currentGrant.createdAt,
                lastVerifiedAt: clock.now,
                status: .active,
                folderLanguage: currentGrant.folderLanguage,
                volumeUUID: fresh.volumeUUID ?? currentGrant.volumeUUID
            )
            // 换之前先试开一次新授权，打不开就不换。
            guard let probeAccess = try? access.beginAccess(grant: recovered) else {
                return false
            }
            probeAccess.end()
            // 设备号变过时先把记录和决定的旧设备号换算掉，避免「始终忽略」「不自动整理」失效。
            var didRemapDeviceID = false
            if let stored = currentGrant.rootIdentity, let current = fresh.rootIdentity,
               let remap = VolumeIdentity.remap(
                   stored: stored,
                   storedVolume: currentGrant.volumeUUID,
                   current: current,
                   currentVolume: fresh.volumeUUID
               ) {
                do {
                    _ = try await repository.remapDeviceID(
                        grantID: currentGrant.id,
                        from: remap.from,
                        to: remap.to
                    )
                    didRemapDeviceID = true
                } catch {
                    return false
                }
            }
            do {
                try await repository.upsertGrant(recovered)
            } catch {
                return false
            }
            guard self.grant?.id == currentGrant.id, self.grant?.status != .removed else {
                return false
            }
            self.grant = recovered
            uiAccess?.end()
            uiAccess = nil
            clearUnavailableGrantBanner()
            if didRemapDeviceID {
                await refreshFromRepository()
            }
            if isBootstrapped {
                await startMaintenance()
            }
            return true
        }

        let succeeded = await performAuthorize(
            url: matchedURL,
            startsMaintenance: isBootstrapped,
            onOwnScanAbort: onOwnScanAbort
        )
        if succeeded {
            banner = Banner(
                level: .info,
                text: String(localized: "整理目录改名或移动过，已继续使用：\(matchedURL.path)")
            )
        }
        return succeeded
    }

    /// 启动、唤醒与定时检查时调用：访问恢复了就重新开始监视与整理。
    func retryAccessIfNeeded() async {
        guard !grantTransitionInProgress, let grant, grant.status == .stale || grant.status == .denied else { return }
        let reactivated = reactivateGrantIfAccessible()
        let recovered: Bool
        if reactivated {
            recovered = true
        } else {
            recovered = await recoverGrantFromHome()
        }
        guard recovered, let updated = self.grant else { return }
        if reactivated {
            try? await repository.upsertGrant(updated)
            guard !grantTransitionInProgress, self.grant?.id == updated.id, self.grant?.status == .active else { return }
        }
        if isBootstrapped {
            // recoverGrantFromHome 已在持有切换锁时启动监视，这里只为重新激活路径补启。
            if reactivated {
                await startMaintenance()
            }
            guard !grantTransitionInProgress, self.grant?.status == .active else { return }
            startScan(allowHomeRecovery: false)
        }
    }

    /// 外接盘重新挂载后，同一个文件夹的 `st_dev` 可能变了。
    ///
    /// 文件身份是设备号 + inode，而 macOS 每次挂载都可能给不同的设备号。设备号一变：
    /// 「始终忽略」「不自动整理」按身份匹配全部失效（自动整理会把用户说过别动的文件搬走），
    /// 每条旧归档记录都会被判成「已被替换」，恢复全部被拒绝。
    ///
    /// 卷 UUID 和根文件夹的 inode 都不变，因此先认出「还是同一个文件夹」，再把存下来的旧设备号
    /// 一次性换成新的（`RepositoryRules.remapDeviceID`）。必须在核对未完成操作与扫描之前做，
    /// 否则核对会拿旧设备号去比对，得出错误的结论。
    ///
    /// - 卷 UUID 不同：绝不换算（换了一块盘）。
    /// - 卷没有 UUID：什么都不动（没有可靠依据）。
    /// - 老授权没存过 UUID：根 inode 相同、书签不过期（`beginAccess` 已拒绝过期书签）就接受，并补存 UUID。
    /// - 可以重复执行：换过之后再进来设备号已经相同，直接返回。
    /// - 换身份失败（存不进去）：返回 false，调用方不得继续扫描或自动整理。
    @discardableResult
    func reconcileVolumeIdentityIfNeeded() async -> Bool {
        // 只能查看时换不进去，也不会扫描或整理：不试，免得失败提示盖掉「只能查看，请更新」。
        guard storageIssue == nil else { return true }
        guard !isExecuting, inFlightAutoSortChains == 0, !isUpdatingHistory, !grantTransitionInProgress,
              var grant, grant.status == .active else { return true }
        // 已经失败过：存储有问题，反复重试只会反复弹提示。重启或重新授权之后再试。
        guard !volumeIdentityMismatch else { return false }
        guard let probe = try? access.beginAccess(grant: grant) else { return true }
        let root = probe.rootURL
        let current = (try? FileInspection.version(at: root))?.identity
        let currentVolume = FileInspection.volumeUUID(at: root)
        probe.end()
        guard let current else { return true }

        guard let stored = grant.rootIdentity else {
            // 老授权没记根身份：补上，之后重新挂载才认得出。
            grant.rootIdentity = current
            grant.volumeUUID = currentVolume
            try? await repository.upsertGrant(grant)
            self.grant = grant
            return true
        }

        guard stored.deviceID != current.deviceID else {
            // 设备号没变。补存缺失的卷 UUID，下次重新挂载才认得出。
            if grant.volumeUUID == nil, let currentVolume {
                grant.volumeUUID = currentVolume
                try? await repository.upsertGrant(grant)
                self.grant = grant
            }
            return true
        }

        // 卷 UUID 不同、卷没有 UUID、根 inode 不同：都不换算。判断放在纯函数里，便于单测。
        guard let remap = VolumeIdentity.remap(
            stored: stored,
            storedVolume: grant.volumeUUID,
            current: current,
            currentVolume: currentVolume
        ) else { return true }

        do {
            _ = try await repository.remapDeviceID(
                grantID: grant.id,
                from: remap.from,
                to: remap.to
            )
        } catch {
            // 换身份没存进去：这一轮不能扫描、不能自动整理，否则会按旧设备号判成「另一个文件」。
            volumeIdentityMismatch = true
            let errorBanner = Banner(
                level: .error,
                text: String(localized: "没能更新这个文件夹的位置信息，这次先不整理。你的文件没有被改动。请点「重新检查」再试；仍然不行再重启应用。")
            )
            volumeIdentityMismatchBannerID = errorBanner.id
            banner = errorBanner
            return false
        }

        grant.rootIdentity = current
        grant.volumeUUID = currentVolume
        do {
            try await repository.upsertGrant(grant)
        } catch {
            volumeIdentityMismatch = true
            let errorBanner = Banner(
                level: .error,
                text: String(localized: "没能更新这个文件夹的位置信息，这次先不整理。你的文件没有被改动。请点「重新检查」再试；仍然不行再重启应用。")
            )
            volumeIdentityMismatchBannerID = errorBanner.id
            banner = errorBanner
            return false
        }
        volumeIdentityMismatch = false
        if let mismatchID = volumeIdentityMismatchBannerID, banner?.id == mismatchID {
            banner = nil
        }
        volumeIdentityMismatchBannerID = nil
        self.grant = grant
        return true
    }

    private func markGrantUnavailable(_ error: DirectoryAccessError) async {
        guard var grant else { return }
        grant.status = error == .bookmarkStale || error == .bookmarkResolutionFailed ? .stale : .denied
        grant.lastVerifiedAt = Date()
        try? await repository.upsertGrant(grant)
        self.grant = grant

        let warningBanner = Banner(
            level: .warning,
            text: String(localized: "无法访问该目录，请重新授权后再整理。")
        )
        unavailableGrantBannerID = warningBanner.id
        banner = warningBanner
    }

    // MARK: 刷新

    func refreshFromRepository(includeExecuting: Bool? = nil) async {
        var snapshot = await repository.snapshot()
        if let grant, let updated = snapshot.grants.first(where: { $0.id == grant.id }) {
            self.grant = updated
        }
        // 界面访问权：授权有效时持有一份，供预览与 Finder 定位使用。
        ensureUIAccess()
        // 外接盘重新挂载后设备号变了：先把旧设备号换成新的，再读记录，否则历史里的每条
        // 旧记录都会被判成「已被替换」，恢复入口全部消失。
        if let root = uiAccess?.rootURL,
           let stored = grant?.rootIdentity,
           let current = (try? FileInspection.version(at: root))?.identity,
           stored.deviceID != current.deviceID,
           await reconcileVolumeIdentityIfNeeded() {
            snapshot = await repository.snapshot()
            if let grant, let updated = snapshot.grants.first(where: { $0.id == grant.id }) {
                self.grant = updated
            }
        }

        knownGrants = snapshot.grants
        hasRetiredGrants = snapshot.grants.contains { $0.status == .removed }
        // 只在有当前目录时才有意义：没有授权时界面说的是另一句提示。
        hasRecordsInOtherGrants = grant != nil && snapshot.records.contains { $0.grantID != grant?.id }
        hasRecordsOutsideCurrentGrant = snapshot.records.contains { $0.grantID != grant?.id }
        hasAnyOperationHistory = !snapshot.records.isEmpty || !snapshot.plans.isEmpty
        preferenceRules = snapshot.preferenceRules

        let files = snapshot.files
        let items = composer.compose(
            files: files,
            suggestions: snapshot.suggestions,
            decisions: snapshot.decisions,
            grantID: grant?.id ?? UUID()
        )
        reviewItems = items
        // 记录与可恢复项只显示当前目录的：换过目录后，旧目录的记录按当前目录去「显示」「恢复」
        // 会指到错误的位置。旧目录的记录仍保存着，重新授权那个目录即可看到。
        let currentGrant = grant
        let visibleRecords = snapshot.records
            .filter { $0.grantID == currentGrant?.id }
            .sorted { $0.recordedAt > $1.recordedAt }
        if records != visibleRecords || currentGrant == nil {
            restoreCandidates = []
        }
        records = visibleRecords
        // 废纸篓估算要用所有目录的记录（换目录、移除授权后，旧目录移进废纸篓的文件还在那里占空间）。
        // 保留「从废纸篓恢复」的记录：恢复过的文件要据此从估算里排除。
        trashEstimateRecords = snapshot.records.filter {
            $0.action == .trash || $0.action == .restoreFromTrash
        }
        let directoryPaths = Dictionary(snapshot.grants.map { ($0.id, $0.displayPath) }, uniquingKeysWith: { first, _ in first })
        let shouldIncludeExecuting = includeExecuting ?? !isExecuting
        pendingOperationEntries = snapshot.plans
            .filter { plan in
                plan.pendingReconciliationCount > 0
                    || (shouldIncludeExecuting && plan.items.contains { $0.status == .executing })
            }
            .sorted { $0.createdAt > $1.createdAt }
            .flatMap { plan in
                plan.items
                    .filter { item in
                        item.status == .needsReconciliation
                            || (shouldIncludeExecuting && item.status == .executing)
                    }
                    .map { item in
                        PendingOperationEntry(
                            id: .init(planID: plan.id, itemID: item.id),
                            grantID: plan.grantID,
                            action: plan.action,
                            origin: plan.origin,
                            directoryPath: directoryPaths[plan.grantID],
                            sourcePath: item.sourceRelativePath,
                            targetPath: item.actualRelativePath ?? item.actualTrashPath ?? item.targetRelativePath,
                            issue: item.issue
                        )
                    }
            }

        guard let currentGrant, !visibleRecords.isEmpty else { return }
        let candidates = await restoreService.restoreCandidates(for: visibleRecords, grants: [currentGrant])
        guard grant == currentGrant, records == visibleRecords else { return }
        restoreCandidates = candidates
    }

    /// 确保界面持有一份目录访问权。
    private func ensureUIAccess() {
        guard let grant, grant.status == .active else {
            uiAccess?.end()
            uiAccess = nil
            return
        }
        guard uiAccess == nil else { return }
        uiAccess = try? access.beginAccess(grant: grant)
    }

    /// 当前界面会话下可用于预览的根目录。
    var accessibleRootURL: URL? {
        ensureUIAccess()
        return uiAccess?.rootURL
    }

    // MARK: 决策

    func applyDecision(_ kind: DecisionKind, to item: ReviewItem, snoozeDays: Int? = nil) async {
        await applyDecision(kind, to: [item], snoozeDays: snoozeDays)
    }

    /// 一次把同一个决定应用到多个文件：只写一次状态文件，列表只重建一次。
    ///
    /// 「勾选可见项」后一次忽略上千个文件时，逐条走 `applyDecision(_:to:)` 会把整份状态
    /// 编码并 fsync 上千次，主线程还要把列表重新合成、排序上千次，中途退出只处理了一半。
    func applyDecision(_ kind: DecisionKind, to items: [ReviewItem], snoozeDays: Int? = nil) async {
        guard !items.isEmpty else { return }
        // 到期时刻与列表、到期检查用同一个时钟：三处口径不一致时，
        // 界面会出现「刚选完保留就到期」或「到期了却还抑制着」。
        let now = clock.now
        let expiresAt: Date?
        switch kind {
        case .keep:
            expiresAt = now.addingTimeInterval(thresholds.keepSuppressionInterval)
        case .snooze:
            expiresAt = now.addingTimeInterval(thresholds.snoozeInterval(days: snoozeDays ?? 7))
        case .ignore, .noAutoSort:
            expiresAt = nil
        }

        let decisions = items.map { item in
            UserDecision(
                fileID: item.file.id,
                fileVersion: item.file.version,
                kind: kind,
                expiresAt: expiresAt,
                createdAt: now
            )
        }

        do {
            try await repository.saveDecisions(decisions)
            // 用户明确要求「过一会儿再提醒我」：这个文件到期时要能再提醒一次。
            // 以前它可能出现在更早的摘要里，`notifiedFileIDs` 还记着它，到期后就被当成「旧建议原样不动」而不提醒。
            // 只把文件从已通知集合里去掉，不动 lastDigestAt：每周最多一次的额度照旧。
            if kind == .keep || kind == .snooze {
                let ids = Set(items.map(\.file.id))
                updateSettings { $0.notifiedFileIDs.subtract(ids) }
            }
            // 人工决策优先：这些文件的在途模型结果必须作废，
            // 由 RepositoryRules 的条件提交再次兜底。
            for item in items {
                analysisIssues.removeValue(forKey: item.file.id)
            }
            await refreshFromRepository()
            // 新的决定可能让某些文件不再被抑制，也可能清掉刚刚到期的那条：
            // 到期清单跟着刷新，界面上的「已重新进入列表」才不会说错。
            await refreshDueItems()
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能保存这次选择，文件没有任何变化。"))
        }
    }

    /// 撤销用户对某个文件的决定（始终忽略、这次保留、稍后提醒）。
    func clearDecision(for item: ReviewItem) async {
        if item.suppression == .ignore {
            await undoIgnore(fileID: item.file.id)
            return
        }
        if item.suppression == .noAutoSort || (item.suppression == nil && item.isNoAutoSort) {
            await allowAutoSort(for: item)
            return
        }
        do {
            // 只撤「这次保留」「稍后提醒」，不碰这个文件的其他决定。
            // 以前一次删掉这个文件的全部决定：从记录里恢复过的文件带着「不自动整理」，
            // 撤销保留后那条保护也被删掉，自动整理立刻把它搬回分类目录，
            // 而界面刚刚才说过「之后不会再自动整理这个文件」。
            try await repository.removeDecisions(
                kind: .keep,
                fileID: item.file.id,
                identity: item.file.version.identity
            )
            try await repository.removeDecisions(
                kind: .snooze,
                fileID: item.file.id,
                identity: item.file.version.identity
            )
            await refreshFromRepository()
            await refreshDueItems()
            await runAutoSortIfNeeded()
            await refreshAutoSortPreview()
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能撤销这个决定。"))
        }
    }

    func undoIgnore(fileID: UUID) async {
        // 「始终忽略」按文件身份生效：撤销时也要把跟着同一文件身份记下的那些一起撤掉，
        // 否则界面说「已撤销」，文件却仍被当成忽略。
        let identity = reviewItems.first(where: { $0.file.id == fileID })?.file.version.identity
        do {
            if let identity {
                try await repository.removeIgnoreDecisions(fileID: fileID, identity: identity)
            } else {
                try await repository.removeDecisions(forFileID: fileID)
            }
            await refreshFromRepository()
            // 撤销后可能已经到点：现在就按规则处理，而不是等下一次补扫。
            await refreshDueItems()
            await runAutoSortIfNeeded()
            await refreshAutoSortPreview()
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能撤销忽略。"))
        }
    }

    /// 用户明确点过「允许自动整理」的文件身份。清除历史记录时不再按旧恢复记录重新拦住它们。
    private var allowedAutoSortIdentities: Set<FileIdentity> = []

    /// 允许自动整理之前恢复过、拿回过，或提醒／保留期已到期的文件。
    /// 对「不自动整理」只移除 `.noAutoSort`；对已到期的保留／稍后只移除匹配当前版本的过期 `.keep`／`.snooze`，不会顺手删掉 `.noAutoSort`。
    func allowAutoSort(for item: ReviewItem) async {
        if item.isNoAutoSort || item.suppression == .noAutoSort {
            let identity = item.file.version.identity
            allowedAutoSortIdentities.insert(identity)
            do {
                try await repository.removeDecisions(
                    kind: .noAutoSort,
                    fileID: item.file.id,
                    identity: identity
                )
                await refreshFromRepository()
                await runAutoSortIfNeeded()
                await refreshAutoSortPreview()
            } catch {
                banner = Banner(level: .error, text: String(localized: "没能更新这个文件的自动整理设置。"))
            }
            return
        }
        guard item.hasExpiredKeepOrSnooze else { return }
        let now = clock.now
        do {
            // 只按文件身份与版本找：改名之后决策记的还是旧记录 ID，但仍是同一个文件，
            // 否则按钮会出现，点了却一条都删不掉。
            let expired = await repository.snapshot().decisions.filter { decision in
                decision.fileVersion.identity == item.file.version.identity
                    && (decision.kind == .keep || decision.kind == .snooze)
                    && decision.fileVersion.matches(item.file.version)
                    && !decision.isActive(at: now)
            }
            for decision in expired {
                try await repository.removeDecision(id: decision.id)
            }
            await refreshFromRepository()
            await refreshDueItems()
            await runAutoSortIfNeeded()
            await refreshAutoSortPreview()
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能更新这个文件的自动整理设置。"))
        }
    }

    // MARK: 执行

    typealias PlanError = PlanBuilder.Failure

    /// 窗口以 ID 集合保存勾选状态，不能依赖 ReviewItem 初始为 false 的 isSelected。
    /// 同一入口同时用于归档和废纸篓，避免 UI 和执行计划维护两份不同的选择状态。
    func makePlan(
        action: OperationAction,
        selectedIDs: Set<UUID>,
        categoryOverrides: [UUID: String] = [:]
    ) throws -> OperationPlan {
        guard storageIssue == nil else { throw PlanError.storageUnavailable }
        let items = try PlanBuilder.selection(
            ids: selectedIDs,
            from: reviewItems,
            categoryOverrides: categoryOverrides
        )
        return try makePlan(action: action, selected: items, categoryID: nil)
    }

    /// 由当前选中项构造计划。归档与废纸篓必须分开调用。
    func makePlan(
        action: OperationAction,
        selected items: [ReviewItem],
        categoryID: String?
    ) throws -> OperationPlan {
        guard storageIssue == nil else { throw PlanError.storageUnavailable }
        guard let grant else { throw PlanError.notConfirmed }
        return try PlanBuilder.reviewPlan(
            action: action,
            items: items,
            fallbackCategoryID: categoryID,
            grantID: grant.id,
            now: Date()
        )
    }

    /// 为选中的顶层文件夹构造手动操作计划（移入「文件夹」或移到废纸篓）。
    func makeFolderPlan(
        action: OperationAction,
        folderIDs: Set<String>
    ) throws -> OperationPlan {
        guard storageIssue == nil else { throw PlanError.storageUnavailable }
        guard let grant else { throw PlanError.notConfirmed }
        return try PlanBuilder.folderPlan(
            action: action,
            folderIDs: folderIDs,
            available: topLevelFolders,
            grantID: grant.id,
            now: Date()
        )
    }

    /// 类别 ID → 目标目录相对路径。规则只在 `PlanBuilder` 里维护一份。
    static func archiveDirectoryName(for categoryID: String) -> String? {
        PlanBuilder.archiveDirectoryName(for: categoryID)
    }

    /// 用户在确认对话框中明确批准后调用。
    func execute(
        _ plan: OperationPlan,
        suppressPostActions: Bool = false,
        chainStop: StopFlag? = nil
    ) async -> ExecutionOutcome? {
        guard storageIssue == nil else {
            if !suppressPostActions {
                banner = Banner(level: .error, text: storageIssue ?? String(localized: "无法保存记录，暂不能执行文件操作。"))
            }
            return nil
        }
        guard let grant, grant.id == plan.grantID, grant.status == .active,
              !grantTransitionInProgress else {
            if !suppressPostActions {
                // 授权失效（外接盘拔掉、权限被收回）不是「文件变了」：要让用户去重新授权，
                // 否则再选一次还是同样的结果。
                if self.grant?.id == plan.grantID, let status = self.grant?.status, status != .active {
                    banner = Banner(level: .warning, text: String(localized: "无法访问该目录，请重新授权后再整理。"))
                } else {
                    banner = Banner(level: .warning, text: String(localized: "文件状态已变化，请重新选择。"))
                }
            }
            return nil
        }
        guard !isExecuting, !isUpdatingHistory else {
            if !suppressPostActions {
                // 以前这里静默返回，用户点了按钮却没有任何反应。
                banner = Banner(level: .info, text: String(localized: "正在整理文件，请等这一批完成后再操作。"))
            }
            return nil
        }

        // 文件操作会改变版本，在途分析结果必须作废。
        invalidateAnalysis()

        isExecuting = true
        currentExecutionOrigin = .manual
        mutationEpoch += 1
        executionProgress = (0, plan.items.count)
        defer {
            isExecuting = false
            currentExecutionOrigin = nil
            mutationEpoch += 1
            if !suppressPostActions {
                if plan.action.isRestore || plan.items.contains(where: \.isDirectory) {
                    startScan()
                } else {
                    runPendingRescanIfNeeded()
                }
            }
        }

        return await executePreparedPlan(
            plan,
            grant: grant,
            chainStop: chainStop,
            progressOffset: 0,
            suppressPostActions: suppressPostActions
        )
    }

    /// 在调用方已持有 `isExecuting` 锁时执行单个已确认计划。
    private func executePreparedPlan(
        _ plan: OperationPlan,
        grant: DirectoryGrant,
        chainStop: StopFlag? = nil,
        progressOffset: Int = 0,
        suppressPostActions: Bool = false
    ) async -> ExecutionOutcome? {
        do {
            let outcome = try await executor.execute(
                plan: plan,
                grant: grant,
                chainStop: chainStop,
                onItemUpdate: executionProgressHandler(offset: progressOffset)
            )
            for item in outcome.plan.items where item.status == .succeeded {
                markRecentlyMoved(item.sourceRelativePath)
                if let target = item.targetRelativePath { markRecentlyMoved(target) }
            }
            if !suppressPostActions {
                // 执行器已返回，若收尾落盘失败，仓储里仍停在 executing 的条目需要立刻进入待核对列表。
                await refreshFromRepository(includeExecuting: true)
                publishMoves(plans: [outcome.plan], origin: plan.origin)

                let succeeded = outcome.plan.succeededCount
                let skipped = outcome.plan.skippedCount + outcome.plan.failedCount
                if outcome.abortedByLoggingFailure {
                    showOperationLoggingFailure()
                } else {
                    let pending = outcome.plan.pendingReconciliationCount
                    let summary: String
                    if skipped > 0 {
                        summary = Self.partialResultText(action: plan.action, succeeded: succeeded, skipped: skipped)
                    } else {
                        summary = succeeded > 0
                            ? Self.successResultText(action: plan.action, succeeded: succeeded)
                            : String(localized: "没有执行任何操作")
                    }
                    let text = pending > 0
                        ? LocalizedText.sentences([summary, String(localized: "\(pending) 项待核对")])
                        : summary
                    banner = Banner(level: skipped > 0 || pending > 0 ? .warning : .info, text: text)
                }
            }
            return outcome
        } catch {
            if !suppressPostActions {
                banner = Banner(
                    level: .error,
                    text: String(localized: "操作未开始：没能写入执行记录，文件没有任何变化。")
                )
            }
            return nil
        }
    }

    private static func successResultText(action: OperationAction, succeeded: Int) -> String {
        switch action {
        case .archive: String(localized: "已归档 \(succeeded) 项。")
        case .trash: String(localized: "已移到废纸篓 \(succeeded) 项。")
        case .restore: String(localized: "已恢复 \(succeeded) 项。")
        case .restoreFromTrash: String(localized: "已从废纸篓恢复 \(succeeded) 项。")
        }
    }

    private static func partialResultText(action: OperationAction, succeeded: Int, skipped: Int) -> String {
        switch action {
        case .archive: String(localized: "已归档 \(succeeded) 项，\(skipped) 项被跳过或失败。")
        case .trash: String(localized: "已移到废纸篓 \(succeeded) 项，\(skipped) 项被跳过或失败。")
        case .restore: String(localized: "已恢复 \(succeeded) 项，\(skipped) 项被跳过或失败。")
        case .restoreFromTrash: String(localized: "已从废纸篓恢复 \(succeeded) 项，\(skipped) 项被跳过或失败。")
        }
    }

    private func showOperationLoggingFailure() {
        banner = Banner(
            level: .error,
            text: String(localized: "记录写入失败，已停止后续操作。部分文件需要核对，请查看记录。")
        )
    }

    /// 回调可能晚到或乱序，只有当前批次可以递增进度。
    private func executionProgressHandler(offset: Int = 0) -> @Sendable (OperationItem) -> Void {
        let epoch = mutationEpoch
        let total = executionProgress.total
        let finishedIDs = ProgressCounter()
        return { [weak self] item in
            guard item.status.isTerminal else { return }
            let done = min(offset + finishedIDs.insert(item.id), total)
            Task { @MainActor in
                guard let self else { return }
                // 每成功一项就记下它刚离开（或回到）的顶层名字：目录事件往往在批次还没跑完时
                // 就到了，等整批结束才记会让这些事件看起来像「外面改的」，白扫一遍。
                if item.status == .succeeded {
                    self.markRecentlyMoved(item.sourceRelativePath)
                    if let target = item.targetRelativePath { self.markRecentlyMoved(target) }
                }
                guard self.mutationEpoch == epoch, done > self.executionProgress.done else { return }
                self.executionProgress = (done, total)
            }
        }
    }

    func stopExecution() {
        let stoppingAutoSort = currentExecutionOrigin == .autoSort
            || (inFlightAutoSortChains > 0 && currentExecutionOrigin != .manual)
        // 手动批次与自动整理都在这里停：自动整理由好几批组成，只停执行器只会停掉当前这一批。
        requestAutoSortStop()
        batchRestoreStop.set()
        executor.stopFlag.set()
        if stoppingAutoSort {
            // 用户在自动整理进行中点了停止：关闭当前目录的自动整理，但保留已做过选择的路径记录，
            // 这样后续重评估、补扫与定时扫描都不会继续搬剩下的文件；需要时可再次开启并预览。
            updateSettings {
                $0.autoSortEnabled = false
            }
            banner = Banner(
                level: .info,
                text: String(localized: "已停止。自动整理已关闭，剩下的文件留在原处；需要时可以重新开启。")
            )
        }
    }

    /// 是否已过自动维护缓冲期（供界面标注"刚发现"）。
    func isBeyondBuffer(_ item: ReviewItem) -> Bool {
        composer.isBeyondBuffer(item.file)
    }

    // MARK: 自动整理

    /// 自动整理状态，供界面显示。
    private(set) var lastAutoSortSummary: AutoSortSummary?

    // MARK: 文件去向

    /// 最近一次实际搬动了文件的整理（自动或手动确认），驱动「刚刚搬去了哪」的动画提示。
    private(set) var lastMoveBatch: MoveBatch?
    /// 最近一次整理（归档或移到废纸篓）涉及的计划 ID，供「恢复这一批」跨多计划自动整理精准定位。
    private(set) var lastMoveBatchPlanIDs: Set<UUID> = []

    /// 每次整理搬动了文件之后调用（主线程）。应用用它弹出去向提示；测试宿主里不设置。
    @ObservationIgnored var onMovesCompleted: (@MainActor (MoveBatch) -> Void)?

    /// 暂停之后调用（主线程）。应用用它停掉清理概览里已经跑起来的定时检查：
    /// 菜单栏、面板、设置三处都走 `setPaused`，挂在这里三处都覆盖到。
    @ObservationIgnored var onPaused: (@MainActor () -> Void)?

    /// 授权目录在 Finder 里显示的名字，例如「下载」。
    var rootDisplayName: String {
        guard let grant else { return String(localized: "下载", comment: "Fallback display name of the Downloads folder") }
        let name = FileManager.default.displayName(atPath: grant.displayPath)
        return name.isEmpty ? URL(fileURLWithPath: grant.displayPath).lastPathComponent : name
    }

    /// Tidy Mac 放进各个文件夹、还没被放回原位的文件（当前目录）。
    /// `restoreCandidates` 还在刷新或为空时不过滤，避免界面闪空。
    var destinationFolders: [DestinationFolder] {
        let missingIDs = Set(restoreCandidates.lazy.filter(\.isSourceMissing).map(\.record.id))
        return Whereabouts.destinations(from: records, grantID: grant?.id, missingRecordIDs: missingIDs)
    }

    private func publishMoves(plans: [OperationPlan], origin: PlanOrigin) {
        let organizePlanIDs = Set(plans.lazy.filter {
            ($0.action == .archive || $0.action == .trash) && $0.succeededCount > 0
        }.map(\.id))
        if !organizePlanIDs.isEmpty {
            lastMoveBatchPlanIDs = organizePlanIDs
            if let grantID = grant?.id,
               plans.contains(where: { organizePlanIDs.contains($0.id) && $0.grantID == grantID }) {
                updateSettings { $0.lastMoveBatch = PersistedMoveBatch(grantID: grantID, planIDs: organizePlanIDs) }
            }
        }
        guard let batch = MoveBatch.from(plans: plans, origin: origin, rootName: rootDisplayName) else { return }
        lastMoveBatch = batch
        onMovesCompleted?(batch)
    }

    struct AutoSortSummary: Sendable, Equatable {
        var movedCount: Int
        var skippedCount: Int
        var at: Date
        /// 各分类的移动数量。
        var byKind: [String: Int]
    }

    /// 扫描完成后自动分类。
    ///
    /// 只移动类型明确、已过缓冲期、用户没有表达过意图的文件。
    /// 认不出的留在原地，不猜。
    @discardableResult
    private func runAutoSortIfNeeded(publish: Bool = true) async -> [OperationPlan] {
        let plans = await runAutoSort(ignoreDelay: false)
        if publish { publishMoves(plans: plans, origin: .autoSort) }
        return plans
    }

    /// 菜单栏「立即整理」入口：先做一次完整扫描（确保刚写入或下载中的文件先通过稳定性检查），
    /// 再跳过等待时间把符合条件的文件立即归位。仍严格遵守忽略/保留/恢复保护、0 字节、
    /// 下载中、配套网页和文件夹不自动移动等所有安全边界。
    func sortNowSkippingDelay() async {
        guard !grantTransitionInProgress, isAutoSortActive, !settings.isPaused,
              let grant, grant.status == .active, storageIssue == nil,
              !isScanning, !isExecuting
        else { return }

        startScan()
        await waitUntilIdle(timeout: 30)

        // 扫描被取消、失败或超时后不再继续：用户按「取消」就是改了主意，
        // 以前这里照样按旧索引跳过等待时间搬文件，刚下载几分钟的文件也被移走。
        guard !grantTransitionInProgress, isAutoSortActive, !settings.isPaused,
              let currentGrant = self.grant, currentGrant.id == grant.id, currentGrant.status == .active,
              storageIssue == nil, !isExecuting, !isScanning, lastScanIssue == nil
        else { return }

        do {
            inFlightAutoSortChains += 1
            defer { inFlightAutoSortChains -= 1 }
            var movedPlans = await runAutoSort(ignoreDelay: true)
            if self.grant?.id == currentGrant.id {
                movedPlans.append(contentsOf: await reclassifyFiledFilesIfNeeded(grant: currentGrant))
            }
            publishMoves(plans: movedPlans, origin: .autoSort)
        }
        guard !grantTransitionInProgress else { return }
        await refreshAutoSortPreview()
        runPendingRescanIfNeeded()
    }

    private func runAutoSort(ignoreDelay: Bool) async -> [OperationPlan] {
        guard !grantTransitionInProgress, isAutoSortActive, !settings.isPaused, let grant, grant.status == .active else { return [] }
        // 卷身份没换成功：现在整理会把文件当成新文件，用户说过的「始终忽略」会失效。
        guard !volumeIdentityMismatch else { return [] }
        // 这个卷不支持不覆盖的原子改名（exFAT 等）：整理一定失败，再试只会每次扫描记一批失败。
        // 用户自己点「现在整理」时照常再试一次（也许换了盘，或用户想再确认一次原因）。
        guard unsupportedVolumeGrantID != grant.id || ignoreDelay else { return [] }
        // 与手动整理走同一道闸：存储不可用时不动文件；有别的整理在进行时不叠加。
        guard storageIssue == nil, !isExecuting, !isUpdatingHistory else { return [] }

        // 占用「执行中」状态。以前自动整理不占用：用户可以同时点手动整理，两批操作交错执行，
        // 界面上也完全看不出正在整理。
        isExecuting = true
        currentExecutionOrigin = .autoSort
        executionProgress = (0, 0)
        mutationEpoch += 1
        autoSortStop.reset()
        defer {
            isExecuting = false
            currentExecutionOrigin = nil
            mutationEpoch += 1
        }

        let snapshot = await repository.snapshot()
        let files = snapshot.files.filter {
            $0.grantID == grant.id && $0.isPresentAtSource && !$0.isArchived
        }
        guard !files.isEmpty else { return [] }
        let filesByID = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // 失败记忆只留还在原位、版本也没变的文件：版本变了就是另一次机会，文件走了就不必再记。
        let versionsByIdentity = Dictionary(
            files.map { ($0.version.identity, $0.version) },
            uniquingKeysWith: { first, _ in first }
        )
        failedAutoSortVersions = failedAutoSortVersions.filter { identity, version in
            versionsByIdentity[identity].map(version.matches) ?? false
        }

        let mediaStems = await archivedMediaStems(for: grant)
        let lockedIdentities = await lockedIdentities(of: files, root: accessibleRootURL)
        let decisions = autoSorter.evaluate(
            files: files,
            decisions: snapshot.decisions,
            preferenceRules: snapshot.preferenceRules,
            autoSortEnabled: true,
            // 等待时间来自设置。以前 AutoSorter 读的是另一份默认值，设置里改了也不生效。
            delayMinutes: settings.autoSortDelayMinutes,
            backlogCutoff: backlogCutoff(for: grant),
            sortedMediaStems: mediaStems,
            topLevelFolders: topLevelFolderNames,
            lockedIdentities: lockedIdentities,
            retryHoldIdentities: retryHoldIdentities(for: files, ignoreDelay: ignoreDelay),
            // 已经知道这个卷不支持安全移动：预览里也说清楚，而不是继续承诺「马上会移入」。
            volumeUnsupported: unsupportedVolumeGrantID == grant.id && !ignoreDelay,
            ignoreDelay: ignoreDelay
        )

        // 按类别分组：每个类别一批。执行器已经支持一批多类别，这里仍按类别分批，批次更小、记录更清楚。
        var groups: [FileKind: [AutoSortDecision]] = [:]
        for decision in decisions where decision.shouldMove {
            groups[decision.kind, default: []].append(decision)
        }
        guard !groups.isEmpty else { return [] }

        var moved = 0
        var loggingFailed = false
        var byKind: [String: Int] = [:]
        var finishedPlans: [OperationPlan] = []
        let total = groups.values.reduce(0) { $0 + $1.count }
        var finished = 0
        executionProgress = (0, total)

        // 分类文件夹的名字被一个普通文件或符号链接占着时，这一类根本放不进去。
        // 以前每次扫描都照样提交一批、每个文件记一条「跳过」，记录越积越多。现在跳过这一类并提示一次。
        let root = accessibleRootURL
        var unusable: Set<String> = []

        // 固定顺序（按类别名），每次运行的批次顺序一致，便于核对记录。
        for (kind, group) in groups.sorted(by: { $0.key.directoryName < $1.key.directoryName }) {
            // 每一批开始前看一眼：用户暂停了、关掉了自动整理、换了目录、按了停止，就不再开始新的一批。
            guard shouldContinueAutoSort(grantID: grant.id) else { break }
            defer {
                finished += group.count
                executionProgress = (finished, total)
            }
            if let root, FiledFileIndex.categoryFolderIsUnusable(root.appendingPathComponent(kind.directoryName)) {
                unusable.insert(kind.directoryName)
                continue
            }
            let items = group.compactMap { decision -> OperationItem? in
                // 找不到对应记录就不动它，不凑一个假版本去碰运气。
                guard let file = filesByID[decision.fileID] else { return nil }
                return OperationItem(
                    fileID: decision.fileID,
                    sourceRelativePath: decision.relativePath,
                    targetRelativePath: "\(kind.directoryName)/\(decision.displayName)",
                    expectedVersion: file.version
                )
            }
            guard !items.isEmpty else { continue }

            // 自动整理没有逐次确认，依据是用户事先开启并看过预览的长期同意。
            // 用 origin 在计划与记录里单独标明，历史里能区分「你点了确认」和「自动执行」。
            let plan = OperationPlan(
                grantID: grant.id,
                action: .archive,
                targetCategoryID: kind.categoryID,
                items: items,
                status: .confirmed,
                createdAt: Date(),
                confirmedAt: Date(),
                origin: .autoSort,
                collisionPolicy: .appendSuffix
            )

            do {
                let outcome = try await executor.execute(
                    plan: plan, grant: grant, chainStop: autoSortStop,
                    onItemUpdate: executionProgressHandler(offset: finished)
                )
                for item in outcome.plan.items where item.status == .succeeded {
                    markRecentlyMoved(item.sourceRelativePath)
                    // 成功的文件从失败记忆里移除：它已经不是「走不动」的那个了。
                    failedAutoSortVersions.removeValue(forKey: item.expectedVersion.identity)
                }
                finishedPlans.append(outcome.plan)
                moved += outcome.plan.succeededCount
                if outcome.plan.succeededCount > 0 {
                    byKind[kind.displayName] = outcome.plan.succeededCount
                }
                if outcome.abortedByLoggingFailure {
                    loggingFailed = true
                    requestAutoSortStop()
                    break
                }
                // 这个卷不支持安全的移动方式：整轮停在这里，只提示一次，不再每个文件记一条失败。
                // 绝不退回会覆盖的改名方式。
                if OperationExecutor.containsUnsupportedVolume(outcome.plan) {
                    unsupportedVolumeGrantID = grant.id
                    showUnsupportedVolumeBanner = true
                    requestAutoSortStop()
                    break
                }
                // 失败的文件记住（身份, 版本）：版本没变就不再每次扫描都重试一遍。
                for item in outcome.plan.items where item.status == .failed {
                    failedAutoSortVersions[item.expectedVersion.identity] = item.expectedVersion
                }
                // 执行器在这一批里收到了停止：剩下的批次也不做。
                if autoSortStop.isSet { break }
            } catch {
                // 自动整理失败不打断用户：保留原文件，下次扫描再试。
                continue
            }
        }

        if showUnsupportedVolumeBanner {
            showUnsupportedVolumeBanner = false
            banner = Banner(
                level: .warning,
                text: String(localized: "这个磁盘不支持安全的移动方式，自动整理已停止。你的文件没有被改动。", comment: "Auto-sort stopped because the volume does not support RENAME_EXCL")
            )
        }

        if unusable != unusableCategoryFolders {
            unusableCategoryFolders = unusable
            if !unusable.isEmpty {
                let names = unusable.sorted()
                    .map { String(localized: "「\($0)」", comment: "Quotes around a category folder name") }
                    .formatted(.list(type: .and))
                banner = Banner(
                    level: .warning,
                    text: String(localized: "\(names)被同名的文件或替身占着，不是文件夹，这几类文件暂不自动整理。把那个文件改个名即可恢复。", comment: "%@ is a list of folder names")
                )
            }
        }

        if moved > 0 {
            lastAutoSortSummary = AutoSortSummary(
                movedCount: moved,
                skippedCount: decisions.filter { !$0.shouldMove }.count,
                at: Date(),
                byKind: byKind
            )
        }

        // 只要这一轮真的执行过计划（哪怕全部失败或跳过），收尾就刷新一次记录列表，
        // 避免失败或跳过记录要等到下一次扫描才可见。
        if !finishedPlans.isEmpty || loggingFailed {
            await refreshFromRepository(includeExecuting: loggingFailed)
        }
        if loggingFailed {
            showOperationLoggingFailure()
        }

        guard moved > 0 else { return [] }
        return finishedPlans
    }

    /// 这次扫描在顶层看到的文件里，哪些是本应用归档过、又被用户拿回来的。
    ///
    /// 按文件身份（设备号 + inode）认：改了名、放到别的名字下、或原来那条索引记录已被
    /// 同名的新下载替换，都还认得出。已经记为「始终忽略」的不重复记。
    /// 「恢复」过的归档不算（恢复本身已经记了忽略，且那是应用自己移回来的）。
    static func filesReturnedToTopLevel(
        discovered: [FileRecord],
        existing: [FileRecord],
        records: [OperationRecord],
        decisions: [UserDecision]
    ) -> [FileRecord] {
        let restoredRecordIDs = Set(records.lazy
            .filter { $0.status == .succeeded && $0.action.isRestore }
            .compactMap(\.restoresRecordID))
        var archived = Set(existing.lazy.filter(\.isArchived).map(\.version.identity))
        for record in records
        where record.status == .succeeded && record.action == .archive && !restoredRecordIDs.contains(record.id) {
            archived.insert((record.versionAfter ?? record.versionBefore).identity)
        }
        guard !archived.isEmpty else { return [] }
        let alreadyHeld = ReviewComposer.noAutoSortIdentities(in: decisions)
            .union(ReviewComposer.ignoredIdentities(in: decisions))
        // 一直待在顶层、从未离开的同一文件（包括在顶层改名），只是普通的重扫，不是「拿回来」。
        let presentBefore = Set(existing.lazy
            .filter { $0.isPresentAtSource && !$0.isArchived }
            .map(\.version.identity))
        return discovered.filter { file in
            let identity = file.version.identity
            guard archived.contains(identity), !alreadyHeld.contains(identity) else { return false }
            return !presentBefore.contains(identity)
        }
    }

    /// 名字被占用、放不进文件的分类文件夹（上一次自动整理时发现的）。
    private(set) var unusableCategoryFolders: Set<String> = []

    /// 廉价探针：只有分类目录里存在「看起来敏感、却不在安全箱」的文件时才值得做重评估。
    private func quickProbeForMisplacedSensitiveFiles() async -> Bool {
        guard let grant else { return false }
        guard let grantAccess = try? access.beginAccess(grant: grant) else { return false }
        defer { grantAccess.end() }
        let root = grantAccess.rootURL
        let reader = archiveReader
        // 列目录、逐个文件名过检测器，代价与归档文件数成正比：放到后台线程，别卡住主线程。
        return await runDetached(priority: .utility) { reader.hasMisplacedSensitiveName(root) }
    }

    /// 纠正已归档文件里的明确错误分类（当前只处理"敏感文件放错位置"）。
    ///
    /// 与新增文件的自动整理分开执行：移动已归档文件的风险更高，
    /// 因此这里只处理安全箱纠正，并受同一套开关与暂停状态约束。
    private func reclassifyFiledFilesIfNeeded(grant: DirectoryGrant) async -> [OperationPlan] {
        guard !grantTransitionInProgress, !autoSortStop.isSet else { return [] }
        // 卷身份没换成功：按旧设备号认不出用户保护过的文件，这时不动任何文件。
        guard !volumeIdentityMismatch else { return [] }
        // 这个卷不支持不覆盖的原子改名（exFAT 等）：即使顶层没有待整理文件，也不要每次扫描重试并记失败。
        guard unsupportedVolumeGrantID != grant.id else { return [] }
        guard isAutoSortActive, !settings.isPaused, self.grant?.id == grant.id, grant.status == .active else { return [] }
        guard !isExecuting else { return [] }

        // 前置检查：只有分类目录里存在"文件名带敏感特征、且不在安全箱"的文件时
        // 才值得开一次访问会话去枚举。目录枚举要遍历 6 个文件夹，
        // 每轮扫描都做会明显拖慢整体耗时（实测让测试套件时间翻倍）。
        let hasReclassifyCandidate = await quickProbeForMisplacedSensitiveFiles()
        guard hasReclassifyCandidate else { return [] }

        // 同样走存储检查并占用执行状态，不与手动整理交错。
        // 注意绝不在这里重置 autoSortStop：前一步自动整理里收到的停止或移除授权，必须一并拦住重评估。
        guard storageIssue == nil, !isExecuting, !isUpdatingHistory, !grantTransitionInProgress, !autoSortStop.isSet,
              shouldContinueAutoSort(grantID: grant.id) else { return [] }
        isExecuting = true
        currentExecutionOrigin = .autoSort
        executionProgress = (0, 0)
        mutationEpoch += 1
        defer {
            isExecuting = false
            currentExecutionOrigin = nil
            mutationEpoch += 1
        }

        let grantAccess: GrantAccess
        do {
            grantAccess = try access.beginAccess(grant: grant)
        } catch {
            return []
        }
        defer { grantAccess.end() }

        let root = grantAccess.rootURL
        let snapshot = await repository.snapshot()
        let records = snapshot.records.filter { $0.grantID == grant.id }
        let reader = archiveReader
        let filed = await runDetached(priority: .utility) { reader.collect(root, records) }
        guard !filed.isEmpty else { return [] }

        // 失败记忆只留还在分类目录里、版本也没变的文件：版本变了就是另一次机会，文件走了就不必再记。
        let versionsByIdentity = Dictionary(
            filed.map { ($0.version.identity, $0.version) },
            uniquingKeysWith: { first, _ in first }
        )
        failedReclassifyVersions = failedReclassifyVersions.filter { identity, version in
            versionsByIdentity[identity].map(version.matches) ?? false
        }

        // 用户表达过意图的文件（忽略、保留、恢复过、自己挪过位置的、亲手确认过归档的）不再纠正。
        let userPlaced = FiledFileIndex.identitiesUserPlaced(
            filed: filed,
            records: records,
            decisions: snapshot.decisions,
            now: clock.now
        )
        let suppressed = userPlaced.union(reclassifyHoldIdentities(for: filed))
        // 锁定的文件改名一定失败：不放进计划，别每次扫描都记一条失败。
        let locked = await lockedIdentities(of: filed.map { ($0.relativePath, $0.version.identity) }, root: root)
        var groups: [FileKind: [AutoSortDecision]] = [:]
        for item in filed {
            guard let decision = autoSorter.reclassification(
                for: item,
                preferenceRules: snapshot.preferenceRules,
                suppressedIdentities: suppressed,
                lockedIdentities: locked
            ) else { continue }
            groups[decision.kind, default: []].append(decision)
        }
        guard !groups.isEmpty else { return [] }

        let total = groups.values.reduce(0) { $0 + $1.count }
        executionProgress = (0, total)
        var finished = 0
        var moved = 0
        var finishedPlans: [OperationPlan] = []
        for (kind, group) in groups.sorted(by: { $0.key.directoryName < $1.key.directoryName }) {
            guard shouldContinueAutoSort(grantID: grant.id) else { break }
            defer {
                finished += group.count
                executionProgress = (finished, total)
            }
            let items = group.compactMap { decision -> OperationItem? in
                // 从相对路径找回版本，供执行器复核。
                guard let source = filed.first(where: { $0.relativePath == decision.relativePath })
                else { return nil }
                return OperationItem(
                    fileID: source.fileID,
                    sourceRelativePath: decision.relativePath,
                    targetRelativePath: "\(kind.directoryName)/\(decision.displayName)",
                    expectedVersion: source.version
                )
            }
            guard !items.isEmpty else { continue }

            let plan = OperationPlan(
                grantID: grant.id,
                action: .archive,
                targetCategoryID: kind.categoryID,
                items: items,
                status: .confirmed,
                createdAt: Date(),
                confirmedAt: Date(),
                origin: .autoSort,
                collisionPolicy: .appendSuffix
            )
            if let outcome = try? await executor.execute(
                plan: plan, grant: grant, chainStop: autoSortStop,
                onItemUpdate: executionProgressHandler(offset: finished)
            ) {
                finishedPlans.append(outcome.plan)
                for item in outcome.plan.items where item.status == .succeeded {
                    markRecentlyMoved(item.sourceRelativePath)
                    failedReclassifyVersions.removeValue(forKey: item.expectedVersion.identity)
                }
                moved += outcome.plan.succeededCount
                if outcome.abortedByLoggingFailure {
                    requestAutoSortStop()
                    await refreshFromRepository(includeExecuting: true)
                    showOperationLoggingFailure()
                    return moved > 0 ? finishedPlans : []
                }
                // 这个卷不支持安全的移动方式：整轮停在这里，只提示一次，不再每个文件记一条失败。
                // 绝不退回会覆盖的改名方式。
                if OperationExecutor.containsUnsupportedVolume(outcome.plan) {
                    unsupportedVolumeGrantID = grant.id
                    showUnsupportedVolumeBanner = true
                    requestAutoSortStop()
                    break
                }
                // 失败的文件记住（身份, 版本）：版本没变就不再每次扫描都重试一遍。
                for item in outcome.plan.items where item.status == .failed {
                    failedReclassifyVersions[item.expectedVersion.identity] = item.expectedVersion
                }
            }
            if autoSortStop.isSet { break }
        }

        if showUnsupportedVolumeBanner {
            showUnsupportedVolumeBanner = false
            banner = Banner(
                level: .warning,
                text: String(localized: "这个磁盘不支持安全的移动方式，自动整理已停止。你的文件没有被改动。", comment: "Auto-sort stopped because the volume does not support RENAME_EXCL")
            )
        }

        // 只要这一轮真的执行过计划（哪怕全部失败或跳过），收尾就刷新一次记录列表，
        // 避免纠正失败的记录要等到下一次扫描才可见。
        guard !finishedPlans.isEmpty else { return [] }
        await refreshFromRepository()

        guard moved > 0 else { return [] }
        return finishedPlans
    }

    /// 用户切换自动整理。
    ///
    /// 任何一次明确的切换都算「已做出选择」，之后不再询问。
    func setAutoSortEnabled(_ enabled: Bool) async {
        if !enabled {
            // 正在跑的那一批在当前文件之后停下，后面的批次不再开始。
            requestAutoSortStop()
        }
        let path = grant?.displayPath
        updateSettings {
            $0.autoSortEnabled = enabled
            // 还没有授权目录时不算做过选择：等授权了具体目录，再针对它询问并预览。
            $0.autoSortDecided = path != nil
            $0.autoSortConsentPath = path
        }
        if enabled {
            inFlightAutoSortChains += 1
            defer { inFlightAutoSortChains -= 1 }
            var movedPlans = await runAutoSortIfNeeded(publish: false)
            if let grant {
                movedPlans.append(contentsOf: await reclassifyFiledFilesIfNeeded(grant: grant))
            }
            publishMoves(plans: movedPlans, origin: .autoSort)
        }
        guard !grantTransitionInProgress else { return }
        await refreshAutoSortPreview()
        runPendingRescanIfNeeded()
    }

    /// 首次选择：开启自动整理，或明确选择只手动整理。
    func chooseAutoSort(_ enabled: Bool) async {
        await setAutoSortEnabled(enabled)
    }

    /// 授权了目录、却还没对「自动整理」做出过选择。界面据此询问一次，询问之前不会移动任何文件。
    ///
    /// 选择只对做选择时的那个目录有效：换了目录（或旧设置不知道是为哪个目录做的选择）就再问一次。
    var needsAutoSortChoice: Bool {
        guard let grant, grant.status != .removed else { return false }
        return !settings.autoSortDecided || settings.autoSortConsentPath != grant.displayPath
    }

    /// 自动整理此刻是否真的对当前目录生效。界面开关和所有自动移动都以它为准，
    /// 不直接看 `settings.autoSortEnabled`：那个值可能是为别的目录、或在旧版本里默认打开的。
    var isAutoSortActive: Bool {
        guard let grant else { return false }
        return settings.autoSortEnabled
            && settings.autoSortDecided
            && settings.autoSortConsentPath == grant.displayPath
    }

    /// 现在授权 `url` 会不会沿用已有的自动整理同意。
    ///
    /// 与 `isAutoSortActive` 同一套条件（开关开着、做过选择、同意就是这个路径），
    /// 再加上 `authorize()` 里「同路径换了文件夹就清掉同意」那一条。
    /// 授权确认框据此决定要不要说明「扫描后会直接移动」。
    func autoSortConsentSurvives(for url: URL) -> Bool {
        let path = url.path
        guard settings.autoSortEnabled, settings.autoSortDecided,
              settings.autoSortConsentPath == path else { return false }
        // 同一个路径上已经是另一个文件夹：授权时会清掉同意（与 authorize() 共用同一套判断）。
        if let current = try? FileInspection.version(at: url).identity {
            let fresh = DirectoryGrant(
                bookmark: Data(),
                displayPath: path,
                rootIdentity: current,
                createdAt: grant?.createdAt ?? Date(),
                volumeUUID: FileInspection.volumeUUID(at: url)
            )
            if Self.pathHoldsDifferentFolder(fresh: fresh, currentGrant: grant, knownGrants: knownGrants) {
                return false
            }
        }
        return true
    }

    /// 自动整理批次之间检查：用户是否让它停下。
    private func shouldContinueAutoSort(grantID: UUID) -> Bool {
        !grantTransitionInProgress
            && isAutoSortActive
            && !settings.isPaused
            && grant?.id == grantID
            && grant?.status == .active
            && !autoSortStop.isSet
            && !Task.isCancelled
    }

    /// 让正在进行的自动整理在当前文件之后停下，不再开始下一批。
    /// 只在当前运行的是自动整理时才设置执行器的停止标志，避免把用户确认过的手动归档或清理也一并停掉。
    private func requestAutoSortStop() {
        autoSortStop.set()
        if currentExecutionOrigin == .autoSort {
            executor.stopFlag.set()
        }
    }

    /// 等在途的整理（含自动整理与重评估完整链路）停下（最多等 `timeout` 秒）。
    /// 换目录或移除授权前调用，免得旧目录上的一批操作在授权被换掉之后还在跑。
    private func waitForExecutionToFinish(timeout: TimeInterval = 10) async {
        let deadline = Date().addingTimeInterval(timeout)
        while (isExecuting || inFlightAutoSortChains > 0), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 按目录记录同意之前做出的明确选择（`autoSortDecided` 为真、却不知道是哪个目录）：
    /// 用到它第一次生效的那个目录上。启动时就是当前目录。
    /// 旧版本默认开启、从没问过用户的设置不在此列：解码时那种情况算「没有选择」。
    private func adoptLegacyAutoSortChoice(for path: String) {
        guard settings.autoSortDecided, settings.autoSortConsentPath == nil else { return }
        updateSettings { $0.autoSortConsentPath = path }
    }

    /// 清掉自动整理的同意（换目录、移除授权、重新建立授权时）。之后会再询问并先预览。
    private func resetAutoSortConsent() {
        guard settings.autoSortDecided || settings.autoSortEnabled || settings.autoSortConsentPath != nil
        else { return }
        updateSettings {
            $0.autoSortEnabled = false
            $0.autoSortDecided = false
            $0.autoSortConsentPath = nil
        }
    }

    /// 设置等待时间。
    func setAutoSortDelay(minutes: Int) async {
        updateSettings { $0.autoSortDelayMinutes = max(1, minutes) }
        // 缩短等待后，有些文件已经到点：现在就整理，而不是让界面说「马上会移入」却等半小时补扫。
        await runAutoSortIfNeeded()
        await refreshAutoSortPreview()
    }

    // MARK: 自动整理预览

    /// 自动整理的积压截止线：首次授权后很短的一段时间内发现的文件算「积压」。
    private func backlogCutoff(for grant: DirectoryGrant) -> Date {
        grant.createdAt.addingTimeInterval(300)
    }

    /// 计算当前的自动整理预览：开启后会立刻移动什么、什么在等时间、最早何时。
    /// 只读，不改任何文件。开启前给用户看，开启后在菜单栏显示状态。
    ///
    /// `includeMediaStems` 决定要不要列「音视频」目录来判断落单字幕：这要读整个目录，
    /// 自动整理没开时，扫描后的例行刷新没人会看到这一项，传 false 跳过；开启前的预览要如实，保持默认。
    /// `includeReclassification` 决定要不要枚举分类目录、算出「开启后会被纠正几个文件」：
    /// 这要遍历所有分类目录，只有开启前的预览需要。
    func computeAutoSortPreview(
        includeMediaStems: Bool = true,
        includeReclassification: Bool = false,
        priority: TaskPriority = .utility
    ) async -> AutoSortPreview {
        guard let grant else { return .empty }
        let snapshot = await repository.snapshot()
        let files = snapshot.files.filter {
            $0.grantID == grant.id && $0.isPresentAtSource && !$0.isArchived
        }
        let mediaStems = includeMediaStems ? await archivedMediaStems(for: grant) : []
        // 锁定的文件不会移动：预览里也要如实说明，不能说「马上会移入」。
        let locked = await lockedIdentities(of: files, root: accessibleRootURL)
        // 刚才失败过的文件同样不会重试：预览也要如实。
        let retryHolds = retryHoldIdentities(for: files, ignoreDelay: false)
        // 已知这个卷不支持安全移动：预览也不能说「马上会移入」。
        let volumeUnsupported = unsupportedVolumeGrantID == grant.id
        let sorter = autoSorter
        let decisions = snapshot.decisions
        let preferenceRules = snapshot.preferenceRules
        let delayMinutes = settings.autoSortDelayMinutes
        let cutoff = backlogCutoff(for: grant)
        let folders = topLevelFolderNames
        var preview = await runDetached(priority: priority) {
            let evaluated = sorter.evaluate(
                files: files,
                decisions: decisions,
                preferenceRules: preferenceRules,
                autoSortEnabled: true,
                delayMinutes: delayMinutes,
                backlogCutoff: cutoff,
                sortedMediaStems: mediaStems,
                topLevelFolders: folders,
                lockedIdentities: locked,
                retryHoldIdentities: retryHolds,
                volumeUnsupported: volumeUnsupported
            )
            return AutoSortPreview(decisions: evaluated)
        }
        // 开启自动整理时还会立刻纠正分类目录里放错的敏感文件：预览必须把这一部分也算进去，
        // 否则对话框会说「不会立刻移动任何东西」，点下去却有文件被搬走。
        if includeReclassification, self.grant?.id == grant.id {
            preview.reclassifiedCount = await reclassificationCandidates(for: grant).count
        }
        return preview
    }

    /// 开启自动整理时会立刻被纠正（移入安全箱）的已归档文件。只读：枚举分类目录、套用同一套规则。
    ///
    /// 与 `reclassifyFiledFilesIfNeeded` 用同一份输入（枚举、用户意图、锁定、规则），
    /// 只是不执行；预览与执行各算一次，结果应当一致。
    private func reclassificationCandidates(for grant: DirectoryGrant) async -> [AutoSortDecision] {
        guard unsupportedVolumeGrantID != grant.id else { return [] }
        guard grant.status == .active, let grantAccess = try? access.beginAccess(grant: grant) else { return [] }
        defer { grantAccess.end() }
        let root = grantAccess.rootURL
        let snapshot = await repository.snapshot()
        let records = snapshot.records.filter { $0.grantID == grant.id }
        let reader = archiveReader
        let filed = await runDetached(priority: .utility) { reader.collect(root, records) }
        guard !filed.isEmpty else { return [] }
        let userPlaced = FiledFileIndex.identitiesUserPlaced(
            filed: filed,
            records: records,
            decisions: snapshot.decisions,
            now: clock.now
        )
        let suppressed = userPlaced.union(reclassifyHoldIdentities(for: filed))
        let locked = await lockedIdentities(of: filed.map { ($0.relativePath, $0.version.identity) }, root: root)
        return filed.compactMap { item in
            autoSorter.reclassification(
                for: item,
                preferenceRules: snapshot.preferenceRules,
                suppressedIdentities: suppressed,
                lockedIdentities: locked
            )
        }
    }

    /// - Parameter forEnableDecision: 为「开启前的预览」刷新。自动整理没开时，例行刷新跳过列「音视频」目录。
    func refreshAutoSortPreview(forEnableDecision: Bool = false) async {
        // 开启前的预览（含 reclassifiedCount）正在计算时，例行刷新直接跳过，
        // 避免新代次把它顶掉，导致确认对话框少报分类文件夹里的待纠正文件。
        if !forEnableDecision,
           let active = activeEnablePreview,
           active.generation == autoSortPreviewGeneration,
           active.grantID == grant?.id {
            return
        }
        autoSortPreviewGeneration += 1
        let generation = autoSortPreviewGeneration
        let grantID = grant?.id
        if forEnableDecision {
            activeEnablePreview = (generation, grantID)
        } else {
            activeEnablePreview = nil
        }
        defer {
            if activeEnablePreview?.generation == generation {
                activeEnablePreview = nil
            }
        }
        let includeMediaStems = forEnableDecision || isAutoSortActive
        let preview = await computeAutoSortPreview(
            includeMediaStems: includeMediaStems,
            // 例行刷新不算「开启后会被纠正几个文件」：那要遍历所有分类目录，只有开启前的预览需要。
            includeReclassification: forEnableDecision,
            priority: forEnableDecision ? .userInitiated : .utility
        )
        // 计算期间目录已换、授权已移除，或者有更新的一次刷新开始了：丢弃旧结果。
        guard autoSortPreviewGeneration == generation, grant?.id == grantID else { return }
        autoSortPreview = preview
    }

    /// 「音视频」目录里已有媒体的主干名，在后台线程读取。
    private func archivedMediaStems(for grant: DirectoryGrant) async -> Set<String> {
        let root = accessibleRootURL ?? URL(fileURLWithPath: grant.displayPath)
        let reader = archiveReader
        return await runDetached(priority: .utility) { reader.mediaStems(root) }
    }

    /// 这次运行里已经失败过、版本还没变的文件身份：自动整理暂时不再重试它们。
    /// 用户自己点「现在整理」（`ignoreDelay`）时照常再试一次。
    private func retryHoldIdentities(for files: [FileRecord], ignoreDelay: Bool) -> Set<FileIdentity> {
        guard !ignoreDelay, !failedAutoSortVersions.isEmpty else { return [] }
        return files.reduce(into: Set<FileIdentity>()) { result, file in
            if let failed = failedAutoSortVersions[file.version.identity], failed.matches(file.version) {
                result.insert(file.version.identity)
            }
        }
    }

    /// 这次运行里纠正失败过、版本还没变的已归档文件身份：暂停自动重试，直到文件变化。
    private func reclassifyHoldIdentities(for filed: [FiledFile]) -> Set<FileIdentity> {
        guard !failedReclassifyVersions.isEmpty else { return [] }
        return filed.reduce(into: Set<FileIdentity>()) { result, item in
            if let failed = failedReclassifyVersions[item.version.identity], failed.matches(item.version) {
                result.insert(item.version.identity)
            }
        }
    }

    /// 这些文件里哪些被锁定（Finder「已锁定」）。每个文件要 lstat 一次，放到后台线程。
    private func lockedIdentities(
        of entries: [(relativePath: String, identity: FileIdentity)],
        root: URL?
    ) async -> Set<FileIdentity> {
        guard let root else { return [] }
        return await runDetached(priority: .utility) {
            var result: Set<FileIdentity> = []
            for entry in entries {
                guard let url = try? PathSafety.resolve(relative: entry.relativePath, under: root) else { continue }
                if FileInspection.isLocked(at: url) { result.insert(entry.identity) }
            }
            return result
        }
    }

    private func lockedIdentities(of files: [FileRecord], root: URL?) async -> Set<FileIdentity> {
        await lockedIdentities(of: files.map { ($0.relativePath, $0.version.identity) }, root: root)
    }

    typealias AutoSortPreviewReadiness = TidyMac.AutoSortPreviewReadiness

    /// 开启前的预览必须基于当前授权目录一次已完成的扫描。
    ///
    /// 暂停维护时不启动扫描，直接返回 `.paused`；若当前目录还没有成功完成过扫描，
    /// 先启动一次扫描并等待完成，仍未完成则返回 `.scanIncomplete`。只有 `.ready` 才会刷新并采信预览。
    @discardableResult
    func prepareAutoSortPreview() async -> AutoSortPreviewReadiness {
        guard !settings.isPaused else { return .paused }
        guard let grant, grant.status == .active else { return .noActiveGrant }
        // 只能查看时扫不了（见 `startScan`）：等下去也不会完成，直接说「还没扫描完」，不要白等一分钟。
        guard storageIssue == nil else { return .scanIncomplete }
        await waitUntilIdle(timeout: 30)
        guard !settings.isPaused else { return .paused }
        guard let currentGrant = self.grant, currentGrant.id == grant.id, currentGrant.status == .active else {
            return .noActiveGrant
        }
        if lastCompletedScanGrantID != currentGrant.id {
            startScan()
            await waitUntilIdle(timeout: 60)
        }
        guard !settings.isPaused else { return .paused }
        guard let finalGrant = self.grant, finalGrant.id == currentGrant.id else {
            return .noActiveGrant
        }
        guard lastCompletedScanGrantID == finalGrant.id else {
            return .scanIncomplete
        }
        await refreshAutoSortPreview(forEnableDecision: true)
        return .ready
    }

    /// 记下本应用刚移动过的顶层文件名，用于识别「自己的操作」引起的目录事件。
    private func markRecentlyMoved(_ relativePath: String) {
        guard !relativePath.contains("/") else { return }
        recentlyMovedSources[relativePath] = Date()
    }

    /// 之前因为正在扫描／执行而积压的补扫请求，在空闲时兑现。
    private func runPendingRescanIfNeeded() {
        guard !grantTransitionInProgress, !isUpdatingHistory, rescanRequested, !isScanning, !isExecuting else { return }
        let fromWatch = watchRescanPending
        let startedBefore = scansStarted
        startScan()
        if fromWatch, scansStarted > startedBefore {
            lastWatchScanStartedAt = .now
        }
    }

    /// 定时检查（每分钟一次，由菜单栏常驻视图的定时器调用）。
    ///
    /// 以前没有任何东西会在「到点」时去重新检查：「24 小时后整理」只会在下一次碰巧触发扫描时才兑现，
    /// 于是文件过了点也静静地躺在那里。现在：
    /// - 到了某个文件的最早可整理时刻，立刻重新扫描并整理；
    /// - 兜底：目录事件可能丢失（例如扫描期间到来的），超过 30 分钟没扫描或当前目录还没扫完过就补扫一次。
    /// 如果 Mac 在睡眠，这里自然不会运行；醒来后（唤醒通知与下一次定时）会立刻补上。
    func runScheduledScanIfNeeded() {
        // 只能查看时扫不了：没有写入能力，扫描结果无处可存，每分钟重扫只会反复失败。
        guard isBootstrapped, storageIssue == nil, !settings.isPaused, !isScanning, !isExecuting else { return }
        let now = clock.now
        // 访问失败过的目录：每 5 分钟试一次能否恢复（外接盘插回、权限恢复）。
        if let status = grant?.status, status == .stale || status == .denied {
            if lastAccessRetryAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true {
                lastAccessRetryAt = now
                Task { await retryAccessIfNeeded() }
            }
            return
        }
        guard let grant, grant.status == .active else { return }
        let due = isAutoSortActive
            && (autoSortPreview.nextEligibleAt.map { $0 <= now } ?? false)
        let stale = lastCompletedScanGrantID != grant.id
            || (lastScanFinishedAt.map { now.timeIntervalSince($0) > 1_800 } ?? true)
        if let scanCancelledAt, isScanCancellationActive {
            // 冷却期内只放行取消之后才到点的等待文件：
            // 既避免刚取消就把同一轮扫重启，也避免 nextEligibleAt 停在更早的文件上挡住后续到点文件。
            let newlyDue = isAutoSortActive
                && autoSortPreview.upcoming.contains { item in
                    guard let eta = item.eta else { return false }
                    return eta > scanCancelledAt && eta <= now
                }
            if newlyDue { startScan() }
            return
        }
        if due || stale { startScan() }
    }

    // MARK: 内容分析（M4）

    /// 刷新模型可用性。应用进入前台、用户开启开关或点击"重新检查"时调用。
    func refreshClassifierAvailability() async {
        let availability = await classifierCoordinator.availability()
        if !settings.contentAnalysisEnabled {
            classifierStatus = .disabled
            return
        }
        switch availability {
        case .available:
            classifierStatus = .available
        default:
            classifierStatus = .unavailable(reason: availability.localizedDescription)
        }
    }

    func retryContentAnalysis() async {
        await refreshClassifierAvailability()
        guard classifierStatus == .available, !isScanning, !isExecuting else { return }
        invalidateAnalysis()
        startContentAnalysisIfNeeded()
    }

    /// 取消正在进行的分析。立即让结果失效，不等待模型退出。
    func cancelAnalysis() {
        analysisCancelFlag.set()
        currentBatchCancelFlag.set()
        if case let .running(done, total) = analysisState {
            analysisState = .cancelling(done: done, total: total)
        }
        let cancelledGeneration = analysisGeneration
        let fallbackDelay = cancelFallbackDelay
        let fallbackWait = cancelFallbackWait
        Task { await classifierCoordinator.invalidate() }
        // 模型可能卡在一次推理里迟迟不返回：结果已经作废，界面不必一直显示「正在停止」。
        // 几秒后仍未退出就直接回到空闲；迟到的结果会被协调器按修订号丢弃。
        cancelFallbackTask = Task { [weak self] in
            do {
                if let fallbackWait {
                    try await fallbackWait(fallbackDelay)
                } else {
                    try await Task.sleep(for: fallbackDelay)
                }
            } catch {
                return
            }
            guard let self,
                  self.analysisGeneration == cancelledGeneration,
                  case .cancelling = self.analysisState else { return }
            self.analysisGeneration += 1
            self.analysisCancelFlag.set()
            self.currentBatchCancelFlag.set()
            self.analysisTask?.cancel()
            self.analysisTask = nil
            self.analysisState = .idle
        }
    }

    /// 作废分析结果（新扫描、换目录、暂停、清缓存、改偏好、开始执行时调用）。
    private func invalidateAnalysis() {
        analysisGeneration += 1
        analysisTask?.cancel()
        analysisTask = nil
        analysisCancelFlag.set()
        currentBatchCancelFlag.set()
        analysisState = .idle
        analysisIssues.removeAll()
        Task { await classifierCoordinator.invalidate() }
    }

    /// 规则建议展示后，异步补充模型建议。
    ///
    /// 不阻塞界面：扫描完成后立即返回，分析在后台串行进行。
    private func startContentAnalysisIfNeeded() {
        let hadRunningTask = analysisTask != nil
        analysisTask?.cancel()
        analysisTask = nil
        currentBatchCancelFlag.set()
        analysisGeneration += 1

        guard settings.contentAnalysisEnabled, !settings.isPaused, let grant else {
            analysisCancelFlag.set()
            analysisState = .idle
            if hadRunningTask {
                analysisIssues.removeAll()
                Task { await classifierCoordinator.invalidate() }
            }
            return
        }

        let candidates = reviewItems.filter {
            ClassificationValidator.isCandidate(item: $0, isBeyondBuffer: composer.isBeyondBuffer($0.file))
        }
        guard !candidates.isEmpty else {
            analysisCancelFlag.set()
            analysisState = .idle
            if hadRunningTask {
                analysisIssues.removeAll()
                Task { await classifierCoordinator.invalidate() }
            }
            return
        }

        let generation = analysisGeneration
        let batchCancelFlag = StopFlag()
        currentBatchCancelFlag = batchCancelFlag
        analysisCancelFlag.reset()
        analysisIssues.removeAll()
        analysisState = .running(done: 0, total: candidates.count)

        let settingsRev = settingsRevision
        let preferenceRev = preferenceRevision
        let coordinator = classifierCoordinator

        analysisTask = Task { [weak self] in
            // 先确认模型可用，避免让界面显示"分析中"却什么都不做。
            let availability = await coordinator.availability()
            guard let self,
                  !Task.isCancelled,
                  self.analysisGeneration == generation else { return }

            guard availability.isAvailable else {
                self.analysisState = .blocked(reason: .modelUnavailable(availability))
                self.classifierStatus = .unavailable(reason: availability.localizedDescription)
                return
            }
            self.classifierStatus = .available

            let cancelFlag = self.analysisCancelFlag
            let finalState = await coordinator.analyze(
                candidates: candidates,
                grant: grant,
                settingsRevision: settingsRev,
                preferenceRevision: preferenceRev,
                onResult: { [weak self] outcome in
                    await MainActor.run {
                        guard let self, self.analysisGeneration == generation else { return }
                        if case let .failure(failure) = outcome.result {
                            self.analysisIssues[outcome.request.fileID] = failure
                        }
                        // 进度随每个结果前进。以前一直显示「0/N」，像是卡住了。
                        switch self.analysisState {
                        case let .running(done, total):
                            self.analysisState = .running(done: min(done + 1, total), total: total)
                        case let .cancelling(done, total):
                            self.analysisState = .cancelling(done: min(done + 1, total), total: total)
                        default:
                            break
                        }
                    }
                },
                isCancelled: { cancelFlag.isSet || batchCancelFlag.isSet }
            )

            guard !Task.isCancelled, self.analysisGeneration == generation else { return }
            // 建议刷新后再结束进度。单项失败原因也继续留在界面上。
            await self.refreshFromRepository()
            guard !Task.isCancelled, self.analysisGeneration == generation else { return }
            self.analysisState = finalState
        }
    }

    /// 用户切换内容分析开关。
    func setContentAnalysisEnabled(_ enabled: Bool) async {
        updateSettings { $0.contentAnalysisEnabled = enabled }
        settingsRevision += 1
        invalidateAnalysis()

        if enabled {
            await refreshClassifierAvailability()
            startContentAnalysisIfNeeded()
        } else {
            classifierStatus = .disabled
            // 关闭后重新生成规则建议：不保留旧模型建议。
            await regenerateRulesOnly()
        }
    }

    /// 丢弃模型建议（或变更偏好规则时一并丢弃旧规则建议）并重建规则建议。保留文件、决策与操作历史。
    private func regenerateRulesOnly(supersedeExistingRules: Bool = false) async {
        let before = await repository.snapshot()
        let suggestionIDsToSupersede = before.suggestions
            .filter { $0.status == .active && (supersedeExistingRules || $0.source == .model) }
            .map(\.id)
        if !suggestionIDsToSupersede.isEmpty {
            try? await repository.updateSuggestionStatus(ids: suggestionIDsToSupersede, status: .superseded)
        }

        // 必须读作废之后的状态：否则会把刚作废的模型建议仍当成"活动建议"，
        // 从而跳过规则建议重建，界面就会出现"建议消失"。
        let after = await repository.snapshot()
        let activeFileIDs = Set(
            after.suggestions.filter { $0.status == .active }.map(\.fileID)
        )

        var rebuilt: [Suggestion] = []
        for file in after.files where !activeFileIDs.contains(file.id) {
            guard file.isPresentAtSource, !file.isArchived else { continue }
            if let suggestion = suggester.suggestion(
                for: RuleBasedSuggester.Context(file: file, preferenceRules: after.preferenceRules)
            ) {
                rebuilt.append(suggestion)
            }
        }
        if !rebuilt.isEmpty {
            try? await repository.saveSuggestions(rebuilt)
        }
        await refreshFromRepository()
    }

    // MARK: 持续维护（M5）

    /// 启动监视并补做到期检查。应用启动、授权变化、暂停状态变化时调用。
    func startMaintenance() async {
        guard let grant, grant.status == .active, !settings.isPaused else {
            watcher.stop()
            return
        }

        watcher.start(root: URL(fileURLWithPath: grant.displayPath)) { [weak self] event in
            Task { @MainActor in
                await self?.handleWatchEvent(event)
            }
        }

        await refreshDueItems()
    }

    /// 目录变化处理。
    ///
    /// 事件只作为"索引可能过期"的线索，真正结论始终来自重新扫描。
    /// 应用自己写入归档目录产生的变化不应触发建议重算（否则会形成循环）。
    /// 保持 internal 以便测试模拟「暂停前已排队、暂停后才送达」的目录事件。
    func handleWatchEvent(_ event: WatchEvent) async {
        lastDirectoryEventAt = Date()

        if event.isOwnArchiveChange {
            // 自己的归档操作：只更新界面，不触发新的建议计算。
            //
            // 但归档目录里可能正在被使用（开发服务器、构建、同步客户端），FSEvents 每秒
            // 都会送来一批事件；每批都完整刷新一遍要重新核对每条历史记录（每个文件几次
            // lstat、废纸篓记录还要解析书签），刷新会排着队比事件来得还慢。
            // 因此合并成一次：有刷新在等就不再排新的，等它的约 2 秒之后再刷。
            // 不能在每次事件时取消重排，否则持续写入会让它永远等不到。
            scheduleOwnArchiveRefresh()
            return
        }

        guard !settings.isPaused else { return }

        // 扫描只看顶层，所以只有「顶层条目」的变化才可能改变扫描结果。
        // 深层子目录里的变动（比如解压出来的项目文件夹里成千上万次写入）与整理无关，
        // 以前每一次都会触发一轮完整扫描。分类文件夹自身的变化、以及本应用刚移走的文件
        // 引起的事件也不算。
        let now = Date()
        recentlyMovedSources = recentlyMovedSources.filter { now.timeIntervalSince($0.value) < 10 }
        let affectsTopLevel = event.changedPaths.contains { path in
            let parts = path.split(separator: "/")
            guard parts.count == 1 else { return false }   // 空串是根目录自身，多段是深层路径
            let name = String(parts[0])
            // Finder 改视图、挪图标、调列宽都会重写 .DS_Store；Office 每次开关文档都留下
            // 「~$」锁文件。扫描器本来就把它们当隐藏项丢掉，扫了也发现不了任何东西。
            // 隐藏项改成看得见的名字时 FSEvents 会同时报上看得见的那个名字；
            // requiresFullRescan 也照样强制扫描，因此这里跳过是安全的。
            if name.hasPrefix(".") || name.hasPrefix("~$") { return false }
            if name == ArchiveCategories.archiveRootName { return false }
            if FileKindClassifier.allDirectoryNames.contains(name) { return false }
            if name == FolderArchive.directoryName { return false }
            if recentlyMovedSources[name] != nil { return false }
            // 浏览器和 yt-dlp 下载过程中的临时文件（.download/.crdownload/.part/.part-FragN/.ytdl）
            // 扫描器本来就会跳过它们；最终改名时会再报一次最终文件名。
            // 不跳过 .aria2：aria2 写的是最终文件名，控制文件消失时要靠这个事件触发扫描。
            if FileInspection.inProgressDownloadSuffixes.contains(where: { $0 != ".aria2" && name.hasSuffix($0) }) { return false }
            if name.contains(".part-Frag") || name.hasSuffix(".ytdl") { return false }
            return true
        }
        guard affectsTopLevel || event.requiresFullRescan else { return }

        // 正在扫描或整理：不丢事件。离上次事件触发的扫描还不到间隔时间时，合并成窗口末尾的一次补扫；
        // 否则照旧记下来，结束后立刻补扫。
        let remaining = remainingWatchScanCooldown()
        guard !isScanning, !isExecuting, !isUpdatingHistory else {
            if remaining > .zero {
                scheduleWatchScan(after: remaining)
            } else {
                rescanRequested = true
                watchRescanPending = true
            }
            return
        }

        if remaining > .zero {
            scheduleWatchScan(after: remaining)
            return
        }

        // 有变化就重新核对索引。requiresFullRescan 时同样走这一步，
        // 因为完整扫描本来就是幂等的。
        let startedBefore = scansStarted
        startScan()
        if scansStarted > startedBefore {
            lastWatchScanStartedAt = .now
        }
    }

    private func remainingWatchScanCooldown() -> Duration {
        guard let lastWatchScanStartedAt else { return .zero }
        let elapsed = lastWatchScanStartedAt.duration(to: .now)
        return elapsed < watchScanMinInterval ? watchScanMinInterval - elapsed : .zero
    }

    /// 顶层事件触发的扫描按最小间隔合并：窗口内只排一次补扫，不每次事件重新计时。
    private func scheduleWatchScan(after delay: Duration) {
        guard !isWatchScanScheduled else { return }
        isWatchScanScheduled = true
        let wait = watchScanWait
        watchScanTask = Task { [weak self] in
            do {
                if let wait {
                    try await wait(delay)
                } else {
                    try await Task.sleep(for: delay)
                }
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.watchScanTask = nil
            self.isWatchScanScheduled = false
            guard !self.settings.isPaused, self.grant?.status == .active else { return }
            guard !self.isScanning, !self.isExecuting, !self.isUpdatingHistory else {
                self.rescanRequested = true
                self.watchRescanPending = true
                return
            }
            let startedBefore = self.scansStarted
            self.startScan()
            if self.scansStarted > startedBefore {
                self.lastWatchScanStartedAt = .now
            }
        }
    }

    private func cancelPendingWatchScan(resetCooldown: Bool = false) {
        watchScanTask?.cancel()
        watchScanTask = nil
        isWatchScanScheduled = false
        watchRescanPending = false
        if resetCooldown {
            lastWatchScanStartedAt = nil
        }
    }

    /// 归档目录里的变化合并成一次刷新。
    ///
    /// 归档目录里正在跑开发服务器、构建或同步时，事件大约每秒一批；每批都完整刷新会让
    /// 刷新排队（要重新核对每条历史记录），用户点「恢复」时还得排在它们后面。
    /// 这里每个窗口最多刷一次：窗口结束时读到的就是那一刻的最新状态，窗口里的事件自然
    /// 也在里面。不能在每次事件时重新计时，否则持续写入会让它永远等不到。
    private func scheduleOwnArchiveRefresh() {
        guard !isOwnArchiveRefreshScheduled else { return }
        isOwnArchiveRefreshScheduled = true
        let delay = ownArchiveRefreshDelay
        let wait = ownArchiveRefreshWait
        ownArchiveRefreshTask = Task { [weak self] in
            do {
                if let wait {
                    try await wait(delay)
                } else {
                    try await Task.sleep(for: delay)
                }
            } catch {
                return
            }
            guard let self else { return }
            // 先放掉「有一轮在等」：刷新期间再到的事件会排下一轮，不会被丢掉。
            self.isOwnArchiveRefreshScheduled = false
            await self.refreshFromRepository()
        }
    }

    /// 刷新到期事项。
    ///
    /// 到期后重新评估，不直接执行旧建议：这里只把事项呈现给用户。
    func refreshDueItems() async {
        guard let grant else {
            dueItems = []
            return
        }
        let snapshot = await repository.snapshot()
        dueItems = dueChecker.dueItems(
            files: snapshot.files,
            decisions: snapshot.decisions,
            grantID: grant.id
        )
    }

    /// 应用运行中定期检查到期事项（启动、唤醒、定时器都可调用）。
    func checkDuePrompts() async {
        guard !settings.isPaused else { return }
        let before = dueItems
        await refreshDueItems()
        // 到期清单变了：列表里的抑制状态是按上一次刷新算的。只刷到期清单的话，
        // 提示条说「已重新进入列表」，文件却还留在「已忽略或稍后」下面、勾选框是灰的，
        // 点「刷新」也看不出任何变化。
        if before != dueItems {
            await refreshFromRepository()
        }
        await maybeSendDigest()
    }

    /// 回到前台／唤醒时补扫离线变化，监视和模型状态都在授权加载后处理。
    func resumeAfterActivation() async {
        guard isBootstrapped else { return }
        refreshLoginItemStatus()
        await refreshClassifierAvailability()
        await refreshNotificationPermission()
        await startMaintenance()
        guard grant?.status == .active, !settings.isPaused else { return }
        if isScanCancellationActive {
            runScheduledScanIfNeeded()
        } else {
            startScan()
        }
        await checkDuePrompts()
    }

    /// 刷新系统通知权限状态（仅在开关开着时只读查询，不弹授权框、不改动开关）。
    func refreshNotificationPermission() async {
        guard settings.notificationsEnabled else {
            notificationsDeniedBySystem = false
            return
        }
        let denied = await notifications.isDenied()
        notificationsDeniedBySystem = settings.notificationsEnabled && denied
    }

    /// 可能发送摘要提醒。
    ///
    /// 只有：用户开启通知、未暂停、确实有需要你决定的可操作项（不含即将自动整理的文件）、且出现新项时才发送。
    private func maybeSendDigest() async {
        guard settings.notificationsEnabled, !settings.isPaused else { return }

        func currentActionable() -> [ReviewItem] {
            let upcomingIDs: Set<UUID> = isAutoSortActive
                ? Set(autoSortPreview.upcoming.map(\.id))
                : []
            return reviewItems.filter { $0.suppression == nil && !upcomingIDs.contains($0.id) }
        }

        var actionable = currentActionable()
        var ids = Set(actionable.map(\.id))
        guard !ids.isEmpty else { return }

        guard digestThrottle.shouldNotify(
            lastSentAt: settings.lastDigestAt,
            actionableFileIDs: ids,
            notifiedFileIDs: settings.notifiedFileIDs
        ) else { return }

        // 预览刷新晚于列表更新，定时器可能恰好夹在两者之间；
        // 节流已通过后再刷新一次预览并重算，避免把即将自动整理的文件计入摘要。
        if isAutoSortActive {
            await refreshAutoSortPreview()
            guard settings.notificationsEnabled, !settings.isPaused else { return }
            actionable = currentActionable()
            ids = Set(actionable.map(\.id))
            guard !ids.isEmpty else { return }
            guard digestThrottle.shouldNotify(
                lastSentAt: settings.lastDigestAt,
                actionableFileIDs: ids,
                notifiedFileIDs: settings.notifiedFileIDs
            ) else { return }
        }

        guard await notifications.deliverDigest(count: actionable.count) else { return }
        updateSettings { settings in
            settings.lastDigestAt = clock.now
            settings.notifiedFileIDs = ids
        }
    }

    /// 暂停／恢复。
    ///
    /// 暂停后停止新扫描、目录监视与提醒；已存在的建议与记录保持不变。
    func setPaused(_ paused: Bool) async {
        updateSettings { $0.isPaused = paused }
        if paused {
            // 正在跑的自动整理在当前文件之后停下：「暂停」要立刻生效，不能等剩下的类别批次跑完。
            requestAutoSortStop()
            watcher.stop()
            abortScan()
            invalidateAnalysis()
            // 归档目录事件的合并刷新也停下：暂停期间不刷新界面状态。
            ownArchiveRefreshTask?.cancel()
            ownArchiveRefreshTask = nil
            isOwnArchiveRefreshScheduled = false
            cancelPendingWatchScan()
            dueItems = []
            // 清理概览的定时检查可能正走到一半：暂停就是不要再动磁盘。
            onPaused?()
        } else {
            await startMaintenance()
            // 暂停期间可能出现新文件，恢复时立即核对，不能只等待下一条事件。
            startScan()
        }
    }

    /// 用户开启通知时的完整流程：先请求系统授权，再记录意图。
    func setNotificationsEnabled(_ enabled: Bool) async {
        guard enabled else {
            notificationsDeniedBySystem = false
            updateSettings { $0.notificationsEnabled = false }
            return
        }

        if let failure = await notifications.requestAuthorization() {
            // 授权失败：不把开关拨成"已开启"。
            notificationsDeniedBySystem = false
            updateSettings { $0.notificationsEnabled = false }
            banner = Banner(level: .warning, text: failure)
            return
        }
        notificationsDeniedBySystem = false
        updateSettings { settings in
            settings.notificationsEnabled = true
            // 开启时重置节流，让第一条摘要可以尽快发出。
            settings.lastDigestAt = nil
            settings.notifiedFileIDs = []
        }
        await maybeSendDigest()
    }

    /// 刷新登录项状态（只读查询；用户在系统设置里改过后，回来要跟着更新开关）。
    func refreshLoginItemStatus() {
        let enabled = loginItems.isEnabled
        if settings.launchAtLoginEnabled != enabled {
            updateSettings { $0.launchAtLoginEnabled = enabled }
        }
    }

    /// 用户切换开机启动。失败时如实显示原因并恢复开关。
    func setLaunchAtLogin(_ enabled: Bool) async {
        if let failure = loginItems.setEnabled(enabled) {
            updateSettings { $0.launchAtLoginEnabled = loginItems.isEnabled }
            banner = Banner(level: .warning, text: failure)
            return
        }
        updateSettings { $0.launchAtLoginEnabled = loginItems.isEnabled }
    }

    /// 停止监视（验收脚本在退出前调用，确保 FSEvents 已释放）。
    func stopMaintenanceForProbe() {
        watcher.stop()
        ownArchiveRefreshTask?.cancel()
        ownArchiveRefreshTask = nil
        isOwnArchiveRefreshScheduled = false
        cancelPendingWatchScan()
    }

    // MARK: 恢复

    func restore(_ candidate: RestoreCandidate) async {
        guard let grant, !grantTransitionInProgress else { return }
        let plan: OperationPlan
        do {
            guard let prepared = try await restoreService.makeRestorePlan(candidate: candidate, grant: grant) else {
                throw RestorePlanUnavailable(reason: String(localized: "这项记录当前无法恢复。"))
            }
            guard self.grant?.id == grant.id, self.grant?.rootIdentity == grant.rootIdentity,
                  !grantTransitionInProgress else { return }
            plan = prepared
        } catch {
            await refreshFromRepository()
            banner = Banner(level: .warning, text: error.localizedDescription)
            return
        }
        let record = candidate.record
        // 文件夹不参与自动整理，直接恢复回顶层即可，不需要写「不自动整理」文件决策。
        if record.isDirectory {
            _ = await execute(plan)
            return
        }
        // 先记下「不自动整理」再执行：execute() 结束时会立刻启动一次重扫，
        // 若决策在那之后才落盘，自动整理可能先读到旧状态，又把刚恢复的文件搬走。
        // 不管恢复时自动整理开没开都记下，既不阻挡之后手动归档，也不会在清除历史后被自动搬走。
        let hold = UserDecision(
            fileID: record.fileID,
            fileVersion: record.versionAfter ?? record.versionBefore,
            kind: .noAutoSort,
            expiresAt: nil,
            createdAt: Date()
        )
        let identity = hold.fileVersion.identity
        allowedAutoSortIdentities.remove(identity)
        // 已经记过（同一文件身份）就不重复记，也不会在失败回滚时误删原有的那条。
        let alreadyHeld = ReviewComposer.noAutoSortIdentities(in: await repository.snapshot().decisions)
            .contains(identity)
        let savedHold = alreadyHeld ? false : (try? await repository.saveDecision(hold)) != nil
        guard let outcome = await execute(plan), outcome.plan.succeededCount > 0 else {
            // 没恢复成功就不该留下这条决定。只撤这一条，不碰这个文件原有的其他决定。
            if savedHold { try? await repository.removeDecision(id: hold.id) }
            return
        }

        if savedHold || alreadyHeld {
            await refreshFromRepository()
            banner = Banner(
                level: .info,
                text: String(localized: "已恢复。之后不会再自动整理这个文件，你仍可以手动归档；在整理窗口里可以「允许自动整理」。")
            )
        }
    }

    /// 「整理记录」里最近一批整理的可恢复摘要。
    struct RestoreBatchSummary: Sendable {
        let planIDs: Set<UUID>
        let origin: PlanOrigin
        let recordedAt: Date
        let available: [RestoreCandidate]
        let unavailable: [RestoreCandidate]

        var totalCount: Int { available.count + unavailable.count }
    }

    /// 批量恢复的结果汇总。
    struct BatchRestoreResult: Equatable, Sendable {
        var restoredCount: Int
        var skippedCount: Int
        var skippedReasons: [String]
        var stoppedByUser: Bool
        var loggingFailed: Bool
    }

    /// 最近一批归档或移到废纸篓记录对应的恢复摘要；没有可恢复项时返回 nil。
    var latestRestoreBatch: RestoreBatchSummary? {
        guard grant != nil else { return nil }
        let eligibleRecords = records.filter {
            ($0.action == .archive || $0.action == .trash) && $0.status == .succeeded
        }
        guard !eligibleRecords.isEmpty else { return nil }

        let matchedLast = eligibleRecords.filter { lastMoveBatchPlanIDs.contains($0.planID) }
        let targetPlanIDs: Set<UUID>
        let batchRecords: [OperationRecord]
        if !matchedLast.isEmpty {
            targetPlanIDs = lastMoveBatchPlanIDs
            batchRecords = matchedLast
        } else if let newest = eligibleRecords.first {
            // 重启后没有内存里的批次 ID，退回最新一条归档/废纸篓记录所属的计划。
            targetPlanIDs = [newest.planID]
            batchRecords = eligibleRecords.filter { $0.planID == newest.planID }
        } else {
            return nil
        }

        let candidateByID = Dictionary(
            restoreCandidates.map { ($0.record.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var available: [RestoreCandidate] = []
        var unavailable: [RestoreCandidate] = []
        for record in batchRecords {
            guard let candidate = candidateByID[record.id] else { continue }
            // 已经恢复过的是成功，不是「已不能恢复」：不计入统计，也不在确认框里当失败列出来。
            if candidate.isAlreadyRestored { continue }
            if candidate.availability.isAvailable {
                available.append(candidate)
            } else {
                unavailable.append(candidate)
            }
        }
        guard !available.isEmpty else { return nil }
        return RestoreBatchSummary(
            planIDs: targetPlanIDs,
            origin: batchRecords[0].origin,
            recordedAt: batchRecords[0].recordedAt,
            available: available,
            unavailable: unavailable
        )
    }

    /// 批量恢复一批记录：先一次性保存「不自动整理」决策，再逐条建计划并执行，
    /// 过程中不逐项重扫、不逐项弹提示，结束后只重扫一次并汇总成一条提示。
    @discardableResult
    func restoreBatch(_ candidates: [RestoreCandidate]) async -> BatchRestoreResult {
        guard !candidates.isEmpty else {
            return BatchRestoreResult(
                restoredCount: 0,
                skippedCount: 0,
                skippedReasons: [],
                stoppedByUser: false,
                loggingFailed: false
            )
        }
        guard storageIssue == nil else {
            banner = Banner(level: .error, text: storageIssue ?? String(localized: "无法保存记录，暂不能执行文件操作。"))
            return BatchRestoreResult(
                restoredCount: 0,
                skippedCount: candidates.count,
                skippedReasons: [],
                stoppedByUser: false,
                loggingFailed: true
            )
        }
        guard let grant, grant.status == .active, !grantTransitionInProgress else {
            banner = Banner(level: .warning, text: String(localized: "无法访问该目录，请重新授权后再整理。"))
            return BatchRestoreResult(
                restoredCount: 0,
                skippedCount: candidates.count,
                skippedReasons: [],
                stoppedByUser: false,
                loggingFailed: false
            )
        }
        guard !isExecuting, !isUpdatingHistory else {
            banner = Banner(level: .info, text: String(localized: "正在整理文件，请等这一批完成后再操作。"))
            return BatchRestoreResult(
                restoredCount: 0,
                skippedCount: candidates.count,
                skippedReasons: [],
                stoppedByUser: false,
                loggingFailed: false
            )
        }

        // 在第一个 await 之前就拿住执行锁并重置停止标记，防止保存保护设置期间自动整理插队，
        // 也保留保存期间收到的停止或移除授权信号。
        invalidateAnalysis()
        batchRestoreStop.reset()
        isExecuting = true
        currentExecutionOrigin = .manual
        mutationEpoch += 1
        executionProgress = (0, candidates.count)
        var restoredCount = 0

        defer {
            isExecuting = false
            currentExecutionOrigin = nil
            mutationEpoch += 1
            if restoredCount > 0 {
                startScan()
            } else {
                runPendingRescanIfNeeded()
            }
        }

        // 先为本批所有非文件夹条目保存「不自动整理」，避免结束后的重扫把刚放回的文件又搬走。
        let existingHeld = ReviewComposer.noAutoSortIdentities(in: await repository.snapshot().decisions)
        var plannedHoldIdentities = existingHeld
        var newlySavedHolds: [UUID: UserDecision] = [:]
        var decisionsToSave: [UserDecision] = []
        for candidate in candidates where !candidate.record.isDirectory {
            let record = candidate.record
            let hold = UserDecision(
                fileID: record.fileID,
                fileVersion: record.versionAfter ?? record.versionBefore,
                kind: .noAutoSort,
                expiresAt: nil,
                createdAt: clock.now
            )
            let identity = hold.fileVersion.identity
            guard plannedHoldIdentities.insert(identity).inserted else { continue }
            newlySavedHolds[record.id] = hold
            decisionsToSave.append(hold)
        }
        if !decisionsToSave.isEmpty {
            do {
                try await repository.saveDecisions(decisionsToSave)
            } catch {
                banner = Banner(
                    level: .error,
                    text: String(localized: "没能保存保护设置，本次恢复未开始。文件没有任何变化。")
                )
                return BatchRestoreResult(
                    restoredCount: 0,
                    skippedCount: candidates.count,
                    skippedReasons: [String(localized: "没能保存保护设置")],
                    stoppedByUser: false,
                    loggingFailed: true
                )
            }
        }
        for candidate in candidates where !candidate.record.isDirectory {
            let identity = (candidate.record.versionAfter ?? candidate.record.versionBefore).identity
            allowedAutoSortIdentities.remove(identity)
        }

        var skippedCount = 0
        var skippedReasons: [String] = []
        var stoppedByUser = false
        var loggingFailed = false
        var holdIDsToRollback: [UUID] = []

        for (index, candidate) in candidates.enumerated() {
            if batchRestoreStop.isSet || Task.isCancelled || grantTransitionInProgress || self.grant?.id != grant.id {
                stoppedByUser = true
                for remaining in candidates[index...] {
                    skippedCount += 1
                    if let hold = newlySavedHolds[remaining.record.id] {
                        holdIDsToRollback.append(hold.id)
                    }
                }
                break
            }

            let plan: OperationPlan
            do {
                guard let prepared = try await restoreService.makeRestorePlan(candidate: candidate, grant: grant) else {
                    throw RestorePlanUnavailable(reason: String(localized: "这项记录当前无法恢复。"))
                }
                guard self.grant?.id == grant.id, self.grant?.rootIdentity == grant.rootIdentity,
                      !grantTransitionInProgress else {
                    stoppedByUser = true
                    for remaining in candidates[index...] {
                        skippedCount += 1
                        if let hold = newlySavedHolds[remaining.record.id] {
                            holdIDsToRollback.append(hold.id)
                        }
                    }
                    break
                }
                plan = prepared
            } catch {
                skippedCount += 1
                skippedReasons.append(error.localizedDescription)
                if let hold = newlySavedHolds[candidate.record.id] {
                    holdIDsToRollback.append(hold.id)
                }
                executionProgress = (min(index + 1, candidates.count), candidates.count)
                continue
            }

            let outcome = await executePreparedPlan(
                plan,
                grant: grant,
                chainStop: batchRestoreStop,
                progressOffset: index,
                suppressPostActions: true
            )
            guard let outcome else {
                skippedCount += 1
                loggingFailed = true
                if let hold = newlySavedHolds[candidate.record.id] {
                    holdIDsToRollback.append(hold.id)
                }
                for remaining in candidates[(index + 1)...] {
                    skippedCount += 1
                    if let hold = newlySavedHolds[remaining.record.id] {
                        holdIDsToRollback.append(hold.id)
                    }
                }
                break
            }

            if outcome.plan.succeededCount > 0 {
                restoredCount += outcome.plan.succeededCount
            } else {
                skippedCount += 1
                let item = outcome.plan.items.first
                if item?.issue == .userStopped {
                    stoppedByUser = true
                } else if let issue = item?.issue {
                    skippedReasons.append(issue.localizedDescription)
                }
                // 待核对条目可能已经移动过文件，保留「不自动整理」更安全；其余未恢复条目回滚。
                if item?.status != .needsReconciliation,
                   let hold = newlySavedHolds[candidate.record.id] {
                    holdIDsToRollback.append(hold.id)
                }
            }

            executionProgress = (min(index + 1, candidates.count), candidates.count)

            if outcome.abortedByLoggingFailure {
                loggingFailed = true
                for remaining in candidates[(index + 1)...] {
                    skippedCount += 1
                    if let hold = newlySavedHolds[remaining.record.id] {
                        holdIDsToRollback.append(hold.id)
                    }
                }
                break
            }
            if outcome.stoppedByUser || batchRestoreStop.isSet {
                stoppedByUser = true
                for remaining in candidates[(index + 1)...] {
                    skippedCount += 1
                    if let hold = newlySavedHolds[remaining.record.id] {
                        holdIDsToRollback.append(hold.id)
                    }
                }
                break
            }
        }

        for holdID in holdIDsToRollback {
            try? await repository.removeDecision(id: holdID)
        }

        await refreshFromRepository(includeExecuting: loggingFailed)

        let level: Banner.Level = loggingFailed ? .error : (skippedCount > 0 ? .warning : .info)
        banner = Banner(
            level: level,
            text: Self.batchRestoreSummaryText(
                restored: restoredCount,
                skipped: skippedCount,
                reasons: skippedReasons,
                stoppedByUser: stoppedByUser,
                loggingFailed: loggingFailed
            )
        )

        return BatchRestoreResult(
            restoredCount: restoredCount,
            skippedCount: skippedCount,
            skippedReasons: skippedReasons,
            stoppedByUser: stoppedByUser,
            loggingFailed: loggingFailed
        )
    }

    private static func batchRestoreSummaryText(
        restored: Int,
        skipped: Int,
        reasons: [String],
        stoppedByUser: Bool,
        loggingFailed: Bool
    ) -> String {
        var seen: Set<String> = []
        let uniqueReasons = reasons.filter { seen.insert($0).inserted }
        let reasonsText = uniqueReasons.prefix(3).formatted(.list(type: .and))

        if loggingFailed {
            if restored > 0 {
                return String(localized: "已放回 \(restored) 个文件，\(skipped) 个没放回：记录写入失败，已停止后续操作。部分文件需要核对，请查看记录。")
            }
            return String(localized: "没能放回文件：记录写入失败，已停止后续操作。部分文件需要核对，请查看记录。")
        }
        if stoppedByUser {
            if skipped == 0 {
                return String(localized: "已放回 \(restored) 个文件。")
            }
            if restored == 0 {
                return String(localized: "已停止恢复，\(skipped) 个文件没放回。剩下的可以再点一次继续。")
            }
            return String(localized: "已放回 \(restored) 个文件，\(skipped) 个没放回（已停止）。剩下的可以再点一次继续。")
        }
        if skipped == 0 {
            return String(localized: "已放回 \(restored) 个文件。")
        }
        if uniqueReasons.isEmpty {
            return String(localized: "已放回 \(restored) 个文件，\(skipped) 个没放回。")
        }
        return String(localized: "已放回 \(restored) 个文件，\(skipped) 个没放回（原因：\(reasonsText)）。")
    }

    // MARK: 偏好

    func addPreferenceRule(condition: PreferenceCondition, categoryID: String) async {
        let existing = await repository.snapshot().preferenceRules.first {
            Self.preferenceConditionsMatch($0.condition, condition)
        }
        let rule = PreferenceRule(
            id: existing?.id ?? UUID(),
            condition: condition,
            targetCategoryID: categoryID,
            isEnabled: true,
            createdAt: existing?.createdAt ?? Date()
        )
        do {
            try await repository.savePreferenceRule(rule)
            // 偏好变更会改变建议优先级，作废在途分析。
            preferenceRevision += 1
            invalidateAnalysis()
            await refreshFromRepository()
            await regenerateRulesOnly(supersedeExistingRules: true)
            await refreshAutoSortPreview()
            startContentAnalysisIfNeeded()
            let categoryName = ArchiveCategories.displayName(for: categoryID)
            let bannerText: String
            if let kind = FileKind.from(categoryID: categoryID), kind.isAutoMovable, kind != .safeBox {
                bannerText = String(localized: "已记住偏好：\(condition.localizedDescription) → 「\(categoryName)」。偏好优先于「安全箱」判断：符合偏好的文件即使看起来像证件、私钥或密码导出，也会放到你指定的类别，不再进入「安全箱」。")
            } else {
                bannerText = String(localized: "已记住偏好：\(condition.localizedDescription) → 「\(categoryName)」")
            }
            banner = Banner(level: .info, text: bannerText)
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能保存偏好规则。"))
        }
    }

    private static func preferenceConditionsMatch(_ lhs: PreferenceCondition, _ rhs: PreferenceCondition) -> Bool {
        switch (lhs, rhs) {
        case let (.fileExtension(a), .fileExtension(b)):
            return a.lowercased() == b.lowercased()
        case let (.uniformType(a), .uniformType(b)):
            return a == b
        default:
            return false
        }
    }

    func deletePreferenceRule(id: UUID) async {
        do {
            try await repository.deletePreferenceRule(id: id)
            preferenceRevision += 1
            invalidateAnalysis()
            await refreshFromRepository()
            await regenerateRulesOnly(supersedeExistingRules: true)
            await refreshAutoSortPreview()
            startContentAnalysisIfNeeded()
        } catch {
            banner = Banner(level: .error, text: String(localized: "没能删除偏好规则。"))
        }
    }

    func setPreferenceRuleEnabled(id: UUID, enabled: Bool) async {
        guard var rule = preferenceRules.first(where: { $0.id == id }) else { return }
        rule.isEnabled = enabled
        try? await repository.savePreferenceRule(rule)
        preferenceRevision += 1
        invalidateAnalysis()
        await refreshFromRepository()
        await regenerateRulesOnly(supersedeExistingRules: true)
        await refreshAutoSortPreview()
        startContentAnalysisIfNeeded()
    }

    // MARK: 设置

    func updateSettings(_ transform: (inout AppSettings) -> Void) {
        var updated = settings
        transform(&updated)
        settings = updated
        settingsStore.save(updated)
    }

    func clearSuggestionCache() async {
        do {
            // 先作废在途分析，避免清除后又被迟到结果写回。
            invalidateAnalysis()
            await classifierCoordinator.clearCache()
            try await repository.clearSuggestionCache()
            await refreshFromRepository()
            await regenerateRulesOnly()
            banner = Banner(level: .info, text: String(localized: "已清除建议缓存。你的保留／忽略选择和操作记录仍然保留。"))
        } catch {
            banner = Banner(level: .error, text: String(localized: "清除失败。"))
        }
    }

    /// 只重新核对当前授权目录，核对服务只读取文件并补记已发生的操作。
    func retryCurrentDirectoryReconciliation() async {
        guard canReconcileCurrentDirectory, let grant else { return }
        isReconcilingHistory = true
        defer {
            isReconcilingHistory = false
            runPendingRescanIfNeeded()
        }
        let flushed = await executor.flushUnsavedFinalPlans(grantID: grant.id)
        let report = await reconciliation.reconcilePendingWork(grantID: grant.id)
        await refreshFromRepository()
        if report.writeFailed || !flushed {
            banner = Banner(
                level: .error,
                text: String(localized: "上次整理的核对结果未能保存。重新打开 Tidy Mac 后会再次核对。")
            )
        } else {
            let remaining = pendingOperationEntries.filter { $0.grantID == grant.id }.count
            banner = remaining == 0
                ? Banner(level: .info, text: String(localized: "当前目录的待核对操作已处理完毕。"))
                : Banner(level: .warning, text: String(localized: "\(remaining) 项待核对"))
        }
    }

    func clearOperationHistory() async {
        guard !isUpdatingHistory, !isExecuting else { return }
        isClearingOperationHistory = true
        defer {
            isClearingOperationHistory = false
            runPendingRescanIfNeeded()
        }
        do {
            let snapshot = await repository.snapshot()
            let now = clock.now
            var existingNoAutoSort = ReviewComposer.noAutoSortIdentities(in: snapshot.decisions)
            var knownByIdentity: [FileIdentity: (fileID: UUID, version: FileVersion)] = [:]
            for file in snapshot.files {
                knownByIdentity[file.version.identity] = (file.id, file.version)
            }
            for record in snapshot.records.sorted(by: { $0.recordedAt < $1.recordedAt }) where record.status == .succeeded {
                let version = record.versionAfter ?? record.versionBefore
                knownByIdentity[version.identity] = (record.fileID, version)
            }
            var toProtect: Set<FileIdentity> = []
            for grant in snapshot.grants {
                let grantRecords = snapshot.records.filter { $0.grantID == grant.id }
                var filed: [FiledFile] = []
                if grant.status != .removed, let grantAccess = try? access.beginAccess(grant: grant) {
                    let root = grantAccess.rootURL
                    let reader = archiveReader
                    filed = await runDetached(priority: .utility) { reader.collect(root, grantRecords) }
                    grantAccess.end()
                }
                for item in filed {
                    knownByIdentity[item.version.identity] = (item.fileID, item.version)
                }
                let userPlaced = FiledFileIndex.identitiesUserPlaced(
                    filed: filed,
                    records: grantRecords,
                    decisions: [],
                    now: now
                )
                let restored = FiledFileIndex.restoredIdentities(in: grantRecords, grantID: grant.id)
                toProtect.formUnion(userPlaced)
                toProtect.formUnion(restored)
            }
            toProtect.subtract(allowedAutoSortIdentities)
            var decisionsToSave: [UserDecision] = []
            for identity in toProtect where existingNoAutoSort.insert(identity).inserted {
                guard let info = knownByIdentity[identity] else { continue }
                decisionsToSave.append(UserDecision(
                    fileID: info.fileID,
                    fileVersion: info.version,
                    kind: .noAutoSort,
                    expiresAt: nil,
                    createdAt: now
                ))
            }
            if !decisionsToSave.isEmpty {
                try await repository.saveDecisions(decisionsToSave)
            }
            try await repository.clearOperationHistory()
            await executor.discardUnsavedFinalPlans()
            lastMoveBatchPlanIDs.removeAll()
            if settings.lastMoveBatch != nil {
                updateSettings { $0.lastMoveBatch = nil }
            }
            allowedAutoSortIdentities.removeAll()
            await refreshFromRepository()
            banner = Banner(level: .info, text: String(localized: "已清除操作记录，找回入口也随之移除。"))
        } catch {
            banner = Banner(level: .error, text: String(localized: "清除失败。"))
        }
    }

    // MARK: 清理

    /// 最近一次清理扫描的结果。只是候选，任何文件都要用户勾选并确认后才会移到废纸篓。
    private(set) var cleanupReport: CleanupReport = .empty
    private(set) var isScanningCleanup = false
    /// 最近一次检查没能读取目录（打不开授权）。此时空报告不代表「没有可清理的文件」。
    private(set) var cleanupScanFailed = false
    @ObservationIgnored private var cleanupScopeRevision = 0
    /// 一次只跑一个清理扫描；被取消（切页）的那次收尾时，后来的请求会接着扫，不会白白返回。
    @ObservationIgnored private let cleanupScanGate = ScanGate()
    /// 进程内重复文件哈希缓存（仅用于扫描；删除前核对绝不使用）。
    @ObservationIgnored private let cleanupHashCache = CleanupHashCache()

    /// 清理范围的标识：授权目录、状态或根目录身份变了就变。清理页用它在换目录、重新授权后自动重新检查。
    var cleanupScopeKey: String {
        guard let grant else { return "none" }
        return "\(grant.id.uuidString)|\(grant.status)|\(grant.rootIdentity.map { "\($0)" } ?? "-")"
    }

    /// 下载目录清理页该显示哪种状态。授权失效或检查失败时绝不能显示成「已经很干净」。
    enum CleanupPageState: Equatable {
        case noGrant, grantUnavailable, scanning, scanFailed, notScanned, clean, hasCandidates
    }

    var cleanupPageState: CleanupPageState {
        guard let grant, grant.status != .removed else { return .noGrant }
        guard grant.status == .active else { return .grantUnavailable }
        if isScanningCleanup && cleanupReport.candidates.isEmpty { return .scanning }
        if cleanupScanFailed { return .scanFailed }
        // 授权刚换过、还没检查过：空报告不代表目录干净。
        if cleanupReport.scannedAt == .distantPast { return .notScanned }
        return cleanupReport.candidates.isEmpty ? .clean : .hasCandidates
    }

    /// 菜单栏面板打开时调用：上次清理检查超过 `maxAge` 才重新检查（只读），
    /// 面板据此显示「可清理 N 个文件」。忙着扫描、整理、已暂停或系统高负载时不检查；
    /// 自动检查用 `.utility` 优先级，不和前台抢磁盘。
    func refreshCleanupSummaryIfStale(maxAge: TimeInterval = 30 * 60) async {
        guard grant != nil, !settings.isPaused, !isScanning, !isExecuting, !isScanningCleanup else { return }
        guard clock.now.timeIntervalSince(cleanupReport.scannedAt) >= maxAge else { return }
        guard !isSystemBusy() else { return }
        await scanForCleanup(priority: .utility)
    }

    /// 面板里提示用：默认会勾选的那些（理由充分的）。与下载目录清理页页头共用同一口径。
    var cleanupSummary: (count: Int, size: Int64)? {
        cleanupReport.suggestedSummary
    }

    /// 在授权目录顶层找可以清理的文件（只读）。
    /// 比对重复文件要读整个文件：用户在清理页点的检查用 .userInitiated，定时检查传 .background。
    /// 外层任务被取消（切页、取消检查）时磁盘读取真的会停，保留上一次的结果。
    func scanForCleanup(priority: TaskPriority = .userInitiated) async {
        guard grant?.status == .active, !grantTransitionInProgress else { return }
        // 正在扫就等它：它是被取消而作废的，就由这次接着扫。
        guard await cleanupScanGate.acquire() else { return }
        var discarded = true
        defer { cleanupScanGate.finish(discarded: discarded) }
        guard let grant, grant.status == .active, !grantTransitionInProgress else { return }
        let scopeRevision = cleanupScopeRevision
        isScanningCleanup = true
        defer { isScanningCleanup = false }
        guard let grantAccess = try? access.beginAccess(grant: grant) else {
            cleanupReport = .empty
            cleanupScanFailed = true
            return
        }
        defer { grantAccess.end() }
        let snapshot = await repository.snapshot()
        let root = grantAccess.rootURL
        let now = clock.now
        let grantID = grant.id
        let customRun = cleanupScan
        let hashCache = cleanupHashCache
        let report = await runCancellable(priority: priority) { isCancelled in
            if let customRun {
                return customRun(root, grantID, snapshot, now, isCancelled)
            }
            return CleanupService.scan(
                root: root,
                grantID: grantID,
                snapshot: snapshot,
                now: now,
                installedAppNames: CleanupScanner.installedApplicationNames(),
                hashCache: hashCache,
                isCancelled: isCancelled
            )
        }
        // 被取消：结果不完整，保留上一次的。
        guard !Task.isCancelled else { return }
        // 扫描期间换了目录：结果作废。
        guard cleanupScopeRevision == scopeRevision, !grantTransitionInProgress else { return }
        discarded = false
        cleanupScanFailed = false
        cleanupReport = report
    }

    enum CleanupPlanError: Error, Equatable {
        case nothingSelected
        case unavailable
        /// 核对后没有一个还能移动（都被改过、移走，或「保留的那份」不在了）。
        case nothingLeftAfterVerification
    }

    struct CleanupConfirmation: Sendable {
        fileprivate let scopeRevision: Int
        fileprivate let candidates: [CleanupCandidate]
        fileprivate let ids: Set<String>

        /// 真正会移动的数量和大小：副本和它的原件同时选中时只动原件，副本留下，不计入。
        var summary: CleanupMoveSummary { CleanupMoveSummary(candidates: candidates) }
        var count: Int { summary.movingCount }
        var size: Int64 { summary.movingSize }
        /// 留下不动的副本数（原件也在这一批里）。
        var pairedCopyCount: Int { summary.pairedCopyCount }
        /// 只算会移动的：留下的副本不会被动，也就不用为它警告。
        var sensitiveCount: Int {
            let paired = pairedCopyIDs
            return candidates.filter { $0.isSensitive && !paired.contains($0.id) }.count
        }
        /// 副本和它的原件同时选中时的副本（核对时只动原件，副本留下）。
        var pairedCopyIDs: Set<String> { CleanupCandidate.copiesWithKeeperAlsoIn(candidates) }
    }

    func prepareCleanup(ids: Set<String>) throws -> CleanupConfirmation {
        guard !ids.isEmpty else { throw CleanupPlanError.nothingSelected }
        guard storageIssue == nil, grant?.status == .active, !grantTransitionInProgress
        else { throw CleanupPlanError.unavailable }
        let candidates = cleanupReport.candidates.filter { ids.contains($0.id) }
        guard candidates.count == ids.count else { throw CleanupPlanError.unavailable }
        return CleanupConfirmation(scopeRevision: cleanupScopeRevision, candidates: candidates, ids: ids)
    }

    /// 用户确认后：再核对一遍，生成移到废纸篓的计划。`dropped` 是核对时被剔除的候选。
    func makeCleanupPlan(_ confirmation: CleanupConfirmation) async throws -> (plan: OperationPlan, dropped: [CleanupCandidate]) {
        guard let grant, cleanupConfirmationIsCurrent(confirmation) else { throw CleanupPlanError.unavailable }
        guard let grantAccess = try? access.beginAccess(grant: grant) else { throw CleanupPlanError.unavailable }
        defer { grantAccess.end() }
        let root = grantAccess.rootURL
        let result = await Task.detached(priority: .userInitiated) {
            CleanupService.verify(confirmation.candidates, root: root)
        }.value
        guard cleanupConfirmationIsCurrent(confirmation) else { throw CleanupPlanError.unavailable }
        guard !result.kept.isEmpty else { throw CleanupPlanError.nothingLeftAfterVerification }
        return (CleanupService.trashPlan(for: result.kept, grantID: grant.id, now: clock.now), result.dropped)
    }

    private func cleanupConfirmationIsCurrent(_ confirmation: CleanupConfirmation) -> Bool {
        guard confirmation.scopeRevision == cleanupScopeRevision,
              let current = try? prepareCleanup(ids: confirmation.ids) else { return false }
        return current.candidates.count == confirmation.candidates.count
            && zip(current.candidates, confirmation.candidates).allSatisfy { $0.matchesConfirmed($1) }
    }

    // MARK: 概览

    struct Overview {
        var reviewable: Int
        var temporaryItems: Int
        var archivableItems: Int
        var needsDecision: Int
        var lastActivityText: String?
        var hasAttentionItems: Bool
    }

    var overview: Overview {
        let actionable = reviewItems.filter { $0.suppression == nil }
        let temporary = actionable.filter { $0.suggestion.kind == .reviewTemporary }.count
        let archivable = actionable.filter { $0.suggestion.kind.categoryID != nil }.count
        let needsDecision = actionable.filter { $0.suggestion.kind == .needsReview }.count

        let lastRecord = records.first
        let hasAttention = pendingReconciliationCount > 0

        return Overview(
            reviewable: actionable.count,
            temporaryItems: temporary,
            archivableItems: archivable,
            needsDecision: needsDecision,
            lastActivityText: lastRecord.map { Self.relativeDateText($0.recordedAt) },
            hasAttentionItems: hasAttention
        )
    }

    static func relativeDateText(_ date: Date) -> String {
        // RelativeDateTimeFormatter 对「此刻」会给出「0 秒钟后」，读起来像「0 秒之后」。
        if abs(date.timeIntervalSinceNow) < 60 { return String(localized: "刚刚", comment: "Relative time: less than a minute ago") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

private extension ItemStatus {
    /// 条目已经有了结果（成功、跳过、失败或待核对）。
    var isTerminal: Bool {
        switch self {
        case .succeeded, .skipped, .failed, .needsReconciliation: true
        case .prepared, .executing: false
        }
    }
}

/// 执行器的进度回调不在主线程上：用锁保护的集合按条目去重计数。
private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<UUID> = []

    func insert(_ id: UUID) -> Int {
        lock.withLock {
            ids.insert(id)
            return ids.count
        }
    }
}
