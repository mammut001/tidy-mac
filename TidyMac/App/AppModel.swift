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
    private let repository: any Repository
    private let scanner: DirectoryScanner
    private let suggester: RuleBasedSuggester
    private let composer: ReviewComposer
    let executor: OperationExecutor
    let reconciliation: ReconciliationService
    let restoreService: RestoreService

    // MARK: 可观察状态

    private(set) var grant: DirectoryGrant?
    private(set) var reviewItems: [ReviewItem] = []
    private(set) var lastScan: ScanSummary = .empty(at: Date())
    private(set) var records: [OperationRecord] = []
    private(set) var restoreCandidates: [RestoreCandidate] = []
    private(set) var preferenceRules: [PreferenceRule] = []
    /// 生产仓储初始化失败时只允许查看，不以临时内存记录执行文件操作。
    let storageIssue: String?
    private(set) var isBootstrapped = false

    var settings: AppSettings

    /// 扫描／执行等耗时操作的进行状态。
    private(set) var isScanning = false
    private(set) var scanProgress = 0
    private(set) var isExecuting = false
    private(set) var executionProgress: (done: Int, total: Int) = (0, 0)

    /// 用户可见的错误与提示。
    var banner: Banner?

    /// 分类器状态。
    private(set) var classifierStatus: ClassifierStatus = .disabled

    /// 内容分析状态，与扫描状态分开：模型慢不应让界面卡住。
    private(set) var analysisState: AnalysisState = .idle

    /// 每个文件的分析失败原因，用于单项说明（不弹全屏错误）。
    private(set) var analysisIssues: [UUID: ClassificationFailure] = [:]

    /// 设置与偏好修订号，用于判定分析结果是否已失效。
    private var settingsRevision = 0
    private var preferenceRevision = 0
    private var analysisTask: Task<Void, Never>?
    /// 外部取消标志：协调器在推理中读取，按钮可立即生效。
    nonisolated let analysisCancelFlag = StopFlag()

    private let classifierCoordinator: ClassificationCoordinator
    private let settingsStore: any SettingsStoring

    // MARK: M5 持续维护

    private let watcher: any DirectoryWatching
    private let loginItems: any LoginItemManaging
    private let notifications: any NotificationDelivering
    private let dueChecker: DueChecker
    private let digestThrottle: DigestThrottle
    private let autoSorter: AutoSorter

    /// 待处理的到期事项（稍后提醒到期、保留期结束）。
    private(set) var dueItems: [DueItem] = []
    /// 最近一次目录事件的时间，用于界面提示"目录刚有变化"。
    private(set) var lastDirectoryEventAt: Date?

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

    /// 待核对的操作条目数量（来自上次中断的计划）。
    private(set) var pendingReconciliationCount = 0

    // MARK: 初始化

    init(
        repository: any Repository,
        access: any DirectoryAccessing = BookmarkDirectoryAccess(),
        thresholds: AppThresholds = .default,
        classifier: (any DocumentClassifying)? = nil,
        extractor: (any ContentExtracting)? = nil,
        settingsStore: any SettingsStoring = UserDefaultsSettingsStore(),
        watcher: (any DirectoryWatching)? = nil,
        loginItems: (any LoginItemManaging)? = nil,
        notifications: (any NotificationDelivering)? = nil,
        clock: any DateProviding = SystemDateProvider(),
        storageIssue: String? = nil,
        automaticallyBootstrap: Bool = true
    ) {
        self.storageIssue = storageIssue
        self.repository = repository
        self.access = access
        self.thresholds = thresholds
        self.settingsStore = settingsStore
        self.scanner = DirectoryScanner(thresholds: thresholds)
        self.suggester = RuleBasedSuggester(thresholds: thresholds)
        self.composer = ReviewComposer(thresholds: thresholds)
        self.executor = OperationExecutor(
            repository: repository,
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
            grant = snapshot.grants.first
        }
        settings = settingsStore.load()

        // 先核对上次中断的计划，不能让用户看到"成功"的假象。
        _ = await reconciliation.reconcilePendingWork()
        await refreshFromRepository()

        // 补做到期检查：应用未运行期间到期的提醒在这里处理。
        await refreshDueItems()

        if pendingReconciliationCount > 0 {
            banner = Banner(
                level: .warning,
                text: "有 \(pendingReconciliationCount) 项上次未完成的操作需要核对，请查看记录。"
            )
        }
        if let storageIssue {
            banner = Banner(level: .error, text: storageIssue)
        }
        isBootstrapped = true
        // 启动依赖完成后再恢复监视，避免 delegate 通知早于订阅或授权加载。
        await refreshClassifierAvailability()
        await startMaintenance()
        if grant?.status == .active, !settings.isPaused {
            startScan()
        }
    }


    // MARK: 授权

    /// 用户通过系统目录选择器授权。
    ///
    /// 只有 `NSOpenPanel.runModal()` 返回 `.OK` 才会走到这里，
    /// 也就是说授权必然来自一次真实的目录选择。代码中没有任何自动授权路径。
    func authorize(url: URL) async {
        do {
            cancelScan()
            let newGrant = try BookmarkDirectoryAccess().makeGrant(for: url, clock: SystemDateProvider())

            // 换目录会作废所有在途分析。
            invalidateAnalysis()

            // 审计：每次授权都留一条记录，便于事后核对授权范围。
            AuthorizationAudit.record(
                path: url.path,
                bundleID: Bundle.main.bundleIdentifier ?? "unknown",
                appWasActive: NSApplication.shared.isActive
            )

            try await repository.upsertGrant(newGrant)
            grant = newGrant
            // 换目录后旧访问权必须释放，否则会一直占着上一份授权。
            uiAccess?.end()
            uiAccess = nil
            banner = Banner(level: .info, text: "已授权：\(url.path)")

            // 撤换目录时清理旧建议，避免旧目录的文件混进新列表。
            try await repository.clearSuggestionCache()
            await refreshFromRepository()
            // 新目录：重新建立监视与到期上下文。
            await startMaintenance()
        } catch {
            banner = Banner(level: .error, text: "无法保存对该目录的访问权限，请重新选择。")
        }
    }

    func removeGrant() async {
        guard let grant else { return }
        cancelScan()
        invalidateAnalysis()
        watcher.stop()
        dueItems = []
        uiAccess?.end()
        uiAccess = nil
        try? await repository.removeGrant(id: grant.id)
        self.grant = nil
        reviewItems = []
        records = []
        restoreCandidates = []
        banner = Banner(level: .info, text: "已移除目录授权。文件没有移动或删除。")
    }

    // MARK: 扫描

    func cancelScan() {
        scanTask?.cancel()
        scanGeneration += 1
        isScanning = false
    }

    func startScan() {
        guard let grant else {
            banner = Banner(level: .info, text: "先选择一个下载目录。")
            return
        }
        guard !isScanning, !isExecuting, !settings.isPaused else { return }

        // 新扫描作废所有在途分析结果。
        invalidateAnalysis()

        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true
        scanProgress = 0
        let startedAt = Date()

        let snapshotFiles = reviewItems.map(\.file)
        let rules = preferenceRules

        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.performScan(
                    grant: grant,
                    existingHint: snapshotFiles,
                    rules: rules,
                    generation: generation
                )
                guard !Task.isCancelled else { return }

                // 过期结果不能覆盖新扫描。
                guard generation == self.scanGeneration else { return }

                self.lastScan = ScanSummary(
                    startedAt: startedAt,
                    finishedAt: Date(),
                    listedFiles: result.listed,
                    addedRecords: result.added,
                    updatedRecords: result.updated,
                    skipped: result.skipped,
                    wasCancelled: result.cancelled
                )
                self.isScanning = false
                await self.refreshFromRepository()

                // 规则建议已展示，再异步补充模型建议。不阻塞扫描界面。
                self.startContentAnalysisIfNeeded()
                // 扫描可能让某些决策失效或到期，同步刷新到期清单。
                await self.refreshDueItems()
                // 自动整理放在最后：先让用户看到文件，再按类型归位。
                await self.runAutoSortIfNeeded()
                // 再纠正已归档文件里的明确错误（例如旧的密码导出卡在「文档」）。
                // 顺序放在新文件整理之后：先把新文件归位，再看已有的是否放错。
                if let grant = self.grant {
                    await self.reclassifyFiledFilesIfNeeded(grant: grant)
                }
            } catch let error as DirectoryAccessError {
                guard generation == self.scanGeneration else { return }
                self.isScanning = false
                await self.markGrantUnavailable(error)
            } catch {
                guard generation == self.scanGeneration else { return }
                self.isScanning = false
                self.banner = Banner(level: .error, text: "扫描失败：\(error.localizedDescription)")
            }
        }
    }

    private struct ScanResult {
        var listed: Int
        var added: Int
        var updated: Int
        var skipped: [SkippedItem]
        var cancelled: Bool
    }

    private func performScan(
        grant: DirectoryGrant,
        existingHint: [FileRecord],
        rules: [PreferenceRule],
        generation: Int
    ) async throws -> ScanResult {
        let grantAccess = try access.beginAccess(grant: grant)
        defer { grantAccess.end() }

        let snapshot = await repository.snapshot()
        let existing = snapshot.files.filter { $0.grantID == grant.id }

        // 扫描器含同步文件 IO 与稳定性等待，不能继承 AppModel 的 MainActor。
        let scanner = self.scanner
        let root = grantAccess.rootURL
        let options = ScanOptions.defaultOptions(thresholds)
        let work = Task.detached {
            try scanner.scan(
                root: root,
                grantID: grant.id,
                existing: existing,
                options: options,
                progress: { [weak self] count in
                    Task { @MainActor in
                        guard let self, self.scanGeneration == generation else { return }
                        self.scanProgress = count
                    }
                },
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

        let previousIDs = Set(existing.map(\.id))
        let discoveredPaths = Set(output.records.map(\.relativePath))
        let vanished = existing
            .filter { $0.isPresentAtSource && !discoveredPaths.contains($0.relativePath) }
            .map(\.id)

        try await repository.applyScanResult(
            grantID: grant.id,
            discovered: output.records,
            vanishedFileIDs: vanished
        )

        let added = output.records.filter { !previousIDs.contains($0.id) }.count
        let updated = output.records.count - added

        // 生成建议：只有超过缓冲期或被手动整理的文件才进入清单。
        // 手动扫描允许查看近期文件，但界面会标注"刚发现"。
        var suggestions: [Suggestion] = []
        for record in output.records {
            if let suggestion = suggester.suggestion(
                for: RuleBasedSuggester.Context(file: record, preferenceRules: rules)
            ) {
                suggestions.append(suggestion)
            }
        }
        try await repository.saveSuggestions(suggestions)

        return ScanResult(
            listed: output.listedFiles,
            added: added,
            updated: updated,
            skipped: output.skipped,
            cancelled: false
        )
    }

    private func markGrantUnavailable(_ error: DirectoryAccessError) async {
        guard var grant else { return }
        grant.status = error == .bookmarkStale || error == .bookmarkResolutionFailed ? .stale : .denied
        grant.lastVerifiedAt = Date()
        try? await repository.upsertGrant(grant)
        self.grant = grant

        banner = Banner(
            level: .warning,
            text: "无法访问该目录，请重新授权后再整理。"
        )
    }

    // MARK: 刷新

    func refreshFromRepository() async {
        let snapshot = await repository.snapshot()
        if let grant, let updated = snapshot.grants.first(where: { $0.id == grant.id }) {
            self.grant = updated
        }
        preferenceRules = snapshot.preferenceRules

        // 界面访问权：授权有效时持有一份，供预览与 Finder 定位使用。
        ensureUIAccess()

        let files = snapshot.files
        let items = composer.compose(
            files: files,
            suggestions: snapshot.suggestions,
            decisions: snapshot.decisions,
            grantID: grant?.id ?? UUID()
        )
        reviewItems = items
        records = snapshot.records.sorted { $0.recordedAt > $1.recordedAt }
        restoreCandidates = await restoreService.restoreCandidates()
        pendingReconciliationCount = snapshot.plans
            .flatMap(\.items)
            .filter { $0.status == .needsReconciliation }
            .count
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
        let now = Date()
        let expiresAt: Date?
        switch kind {
        case .keep:
            expiresAt = now.addingTimeInterval(thresholds.keepSuppressionInterval)
        case .snooze:
            expiresAt = now.addingTimeInterval(thresholds.snoozeInterval(days: snoozeDays ?? 7))
        case .ignore:
            expiresAt = nil
        }

        let decision = UserDecision(
            fileID: item.file.id,
            fileVersion: item.file.version,
            kind: kind,
            expiresAt: expiresAt,
            createdAt: now
        )

        do {
            try await repository.saveDecision(decision)
            // 人工决策优先：该文件的在途模型结果必须作废，
            // 由 RepositoryRules 的条件提交再次兜底。
            analysisIssues.removeValue(forKey: item.file.id)
            await refreshFromRepository()
        } catch {
            banner = Banner(level: .error, text: "没能保存这次选择，文件没有任何变化。")
        }
    }

    func undoIgnore(fileID: UUID) async {
        do {
            try await repository.removeDecisions(forFileID: fileID)
            await refreshFromRepository()
        } catch {
            banner = Banner(level: .error, text: "没能撤销忽略。")
        }
    }

    // MARK: 执行

    enum PlanError: Error {
        case nothingSelected
        case mixedActions
        case missingCategory
        case notConfirmed
        case unavailableSelection
        case storageUnavailable
    }

    /// 窗口以 ID 集合保存勾选状态，不能依赖 ReviewItem 初始为 false 的 isSelected。
    /// 同一入口同时用于归档和废纸篓，避免 UI 和执行计划维护两份不同的选择状态。
    func makePlan(
        action: OperationAction,
        selectedIDs: Set<UUID>,
        categoryOverrides: [UUID: String] = [:]
    ) throws -> OperationPlan {
        guard storageIssue == nil else { throw PlanError.storageUnavailable }
        guard !selectedIDs.isEmpty else { throw PlanError.nothingSelected }
        let selected = reviewItems.filter { selectedIDs.contains($0.id) }
        guard selected.count == selectedIDs.count,
              selected.allSatisfy({ $0.suppression == nil }) else {
            throw PlanError.unavailableSelection
        }
        let items = selected.map { item in
            var copy = item
            copy.isSelected = true
            copy.overriddenCategoryID = categoryOverrides[item.id]
            return copy
        }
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
        let actionable = items.filter { $0.isSelected }
        guard !actionable.isEmpty else { throw PlanError.nothingSelected }

        var operationItems: [OperationItem] = []
        // 归档批次必须落在一个类别上，否则执行前无法确定目标目录。
        var resolvedCategories: Set<String> = []

        for item in actionable {
            switch action {
            case .archive:
                let effectiveCategory: String?
                if let override = item.overriddenCategoryID {
                    effectiveCategory = override
                } else if let category = item.suggestion.kind.categoryID {
                    effectiveCategory = category
                } else {
                    effectiveCategory = categoryID
                }
                // needsReview 的文件必须由用户明确选择类别才能归档。
                guard let effectiveCategory,
                      let directoryName = Self.archiveDirectoryName(for: effectiveCategory)
                else { throw PlanError.missingCategory }

                resolvedCategories.insert(effectiveCategory)
                let target = [directoryName, item.file.displayName].joined(separator: "/")

                operationItems.append(OperationItem(
                    fileID: item.file.id,
                    sourceRelativePath: item.file.relativePath,
                    targetRelativePath: target,
                    expectedVersion: item.file.version
                ))
            case .trash:
                operationItems.append(OperationItem(
                    fileID: item.file.id,
                    sourceRelativePath: item.file.relativePath,
                    targetRelativePath: nil,
                    expectedVersion: item.file.version
                ))
            case .restore, .restoreFromTrash:
                throw PlanError.mixedActions
            }
        }

        // 一批只能有一个归档类别，避免一次确认里出现多个去向难以复核。
        guard resolvedCategories.count <= 1 else { throw PlanError.mixedActions }

        // 类别必须能解析出目标目录，否则执行时会被跳过。
        for category in resolvedCategories {
            guard Self.archiveDirectoryName(for: category) != nil else {
                throw PlanError.missingCategory
            }
        }

        return OperationPlan(
            grantID: grant.id,
            action: action,
            targetCategoryID: action == .archive ? resolvedCategories.first : nil,
            items: operationItems,
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
    }

    /// 类别 ID → 目标目录相对路径（不含文件名）。
    ///
    /// 与 `OperationExecutor.performArchive` 使用同一套规则：
    /// 直观类别（文档／软件／图片…）直接放在根下；旧的手动类别保留在「已归档」下。
    /// 抽成一处避免两处逻辑走偏导致"预览说的位置"与"实际移动到的位置"不一致。
    static func archiveDirectoryName(for categoryID: String) -> String? {
        if let kind = FileKind.from(categoryID: categoryID) {
            return kind.directoryName
        }
        if let legacy = ArchiveCategories.category(id: categoryID) {
            return "\(ArchiveCategories.archiveRootName)/\(legacy.directoryName)"
        }
        return nil
    }

    /// 用户在确认对话框中明确批准后调用。
    func execute(_ plan: OperationPlan) async -> ExecutionOutcome? {
        guard storageIssue == nil else {
            banner = Banner(level: .error, text: storageIssue ?? "无法保存记录，暂不能执行文件操作。")
            return nil
        }
        guard let grant else { return nil }
        guard !isExecuting else { return nil }

        // 文件操作会改变版本，在途分析结果必须作废。
        invalidateAnalysis()

        isExecuting = true
        executionProgress = (0, plan.items.count)
        defer {
            isExecuting = false
            if plan.action.isRestore {
                startScan()
            }
        }

        do {
            let outcome = try await executor.execute(plan: plan, grant: grant) { [weak self] updated in
                Task { @MainActor in
                    guard let self else { return }
                    self.executionProgress = (
                        plan.items.filter { $0.id == updated.id }.count,
                        plan.items.count
                    )
                }
            }
            await refreshFromRepository()


            let succeeded = outcome.plan.succeededCount
            let skipped = outcome.plan.skippedCount + outcome.plan.failedCount
            if outcome.abortedByLoggingFailure {
                banner = Banner(
                    level: .error,
                    text: "记录写入失败，已停止后续操作。部分文件需要核对，请查看记录。"
                )
            } else if skipped > 0 {
                banner = Banner(
                    level: .warning,
                    text: "已\(plan.action.localizedName) \(succeeded) 项，\(skipped) 项被跳过或失败。"
                )
            } else {
                banner = Banner(
                    level: .info,
                    text: "已\(plan.action.localizedName) \(succeeded) 项。"
                )
            }
            return outcome
        } catch {
            banner = Banner(
                level: .error,
                text: "操作未开始：没能写入执行记录，文件没有任何变化。"
            )
            return nil
        }
    }

    func stopExecution() {
        executor.stopFlag.set()
    }

    /// 是否已过自动维护缓冲期（供界面标注"刚发现"）。
    func isBeyondBuffer(_ item: ReviewItem) -> Bool {
        composer.isBeyondBuffer(item.file)
    }

    // MARK: 自动整理

    /// 自动整理状态，供界面显示。
    private(set) var lastAutoSortSummary: AutoSortSummary?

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
    private func runAutoSortIfNeeded() async {
        guard settings.autoSortEnabled, !settings.isPaused, let grant else { return }
        guard !isExecuting else { return }

        let snapshot = await repository.snapshot()
        let files = snapshot.files.filter {
            $0.grantID == grant.id && $0.isPresentAtSource && !$0.isArchived
        }
        guard !files.isEmpty else { return }

        let decisions = autoSorter.evaluate(
            files: files,
            decisions: snapshot.decisions,
            preferenceRules: snapshot.preferenceRules,
            autoSortEnabled: true
        )

        // 按类别分组：一批只能有一个目标类别（执行器的既有约束）。
        var groups: [FileKind: [AutoSortDecision]] = [:]
        for decision in decisions where decision.shouldMove {
            groups[decision.kind, default: []].append(decision)
        }
        guard !groups.isEmpty else { return }

        var moved = 0
        var byKind: [String: Int] = [:]

        for (kind, group) in groups {
            let items = group.map { decision in
                OperationItem(
                    fileID: decision.fileID,
                    sourceRelativePath: decision.relativePath,
                    targetRelativePath: "\(kind.directoryName)/\(decision.displayName)",
                    expectedVersion: files.first { $0.id == decision.fileID }?.version
                        ?? FileVersion(
                            identity: FileIdentity(deviceID: 0, fileID: 0),
                            size: 0,
                            modifiedAt: Date.distantPast,
                            statusChangedAt: Date.distantPast
                        )
                )
            }

            let plan = OperationPlan(
                grantID: grant.id,
                action: .archive,
                targetCategoryID: kind.categoryID,
                items: items,
                status: .confirmed,
                createdAt: Date(),
                confirmedAt: Date()
            )

            do {
                let outcome = try await executor.execute(plan: plan, grant: grant)
                moved += outcome.plan.succeededCount
                if outcome.plan.succeededCount > 0 {
                    byKind[kind.displayName] = outcome.plan.succeededCount
                }
            } catch {
                // 自动整理失败不打断用户：保留原文件，下次扫描再试。
                continue
            }
        }

        guard moved > 0 else { return }

        lastAutoSortSummary = AutoSortSummary(
            movedCount: moved,
            skippedCount: decisions.filter { !$0.shouldMove }.count,
            at: Date(),
            byKind: byKind
        )

        await refreshFromRepository()
    }

    /// 枚举分类目录里已归档的文件，用于纠正错误分类。
    ///
    /// 为什么必须单独枚举：扫描器只列顶层、不递归，因此移进分类目录的文件
    /// 不会出现在 `snapshot.files` 的"在源位置"集合里。
    /// 不补这一步，分类规则升级后旧的错误分类永远无法纠正。
    ///
    /// 只读顶层分类目录的一层，不递归进子目录。
    private func collectFiledFiles(root: URL) -> [FiledFile] {
        let fm = FileManager.default
        var result: [FiledFile] = []

        for kind in FileKind.allCases where kind != .unsorted {
            let directory = root.appendingPathComponent(kind.directoryName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir),
                  isDir.boolValue
            else { continue }
            // 分类目录本身不能是符号链接，避免越过授权范围读写。
            guard (try? FileInspection.fileType(at: directory)) != .symlink else { continue }

            guard let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }

            for entry in entries {
                guard let isRegular = try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile,
                      isRegular == true
                else { continue }
                // 只处理普通文件，符号链接与包跳过。
                guard (try? FileInspection.fileType(at: entry)) == .regular else { continue }
                guard let version = try? FileInspection.version(at: entry) else { continue }

                result.append(FiledFile(
                    // 归档文件脱离了主索引，用"类别 + 文件名"派生稳定 ID。
                    // 这里不需要与主索引的 UUID 对齐：重评估只用于生成新计划。
                    fileID: UUID(),
                    relativePath: "\(kind.directoryName)/\(entry.lastPathComponent)",
                    displayName: entry.lastPathComponent,
                    currentKind: kind,
                    version: version
                ))
            }
        }
        return result
    }

    /// 廉价探针：检查分类目录里是否存在"看起来敏感、却不在安全箱"的文件。
    ///
    /// 只列文件名，不读版本、不比对内容，因此远比完整枚举便宜。
    /// 目的是让"没有错误分类可纠正"的常见情况直接跳过重评估。
    private func quickProbeForMisplacedSensitiveFiles() async -> Bool {
        guard let grant else { return false }
        let grantAccess: GrantAccess
        do {
            grantAccess = try access.beginAccess(grant: grant)
        } catch {
            return false
        }
        defer { grantAccess.end() }

        let fm = FileManager.default
        let root = grantAccess.rootURL

        for kind in FileKind.allCases where kind != .unsorted && kind != .safeBox {
            let directory = root.appendingPathComponent(kind.directoryName, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            for name in names where !name.hasPrefix(".") {
                let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
                if SensitiveContentDetector.shouldRouteToSafeBox(detection, fileName: name) {
                    return true
                }
            }
        }
        return false
    }

    /// 纠正已归档文件里的明确错误分类（当前只处理"敏感文件放错位置"）。
    ///
    /// 与新增文件的自动整理分开执行：移动已归档文件的风险更高，
    /// 因此这里只处理安全箱纠正，并受同一套开关与暂停状态约束。
    private func reclassifyFiledFilesIfNeeded(grant: DirectoryGrant) async {
        guard settings.autoSortEnabled, !settings.isPaused else { return }
        guard !isExecuting else { return }

        // 前置检查：只有分类目录里存在"文件名带敏感特征、且不在安全箱"的文件时
        // 才值得开一次访问会话去枚举。目录枚举要遍历 6 个文件夹，
        // 每轮扫描都做会明显拖慢整体耗时（实测让测试套件时间翻倍）。
        let hasReclassifyCandidate = await quickProbeForMisplacedSensitiveFiles()
        guard hasReclassifyCandidate else { return }

        let grantAccess: GrantAccess
        do {
            grantAccess = try access.beginAccess(grant: grant)
        } catch {
            return
        }
        defer { grantAccess.end() }

        let root = grantAccess.rootURL
        let filed = collectFiledFiles(root: root)
        guard !filed.isEmpty else { return }

        let snapshot = await repository.snapshot()
        var groups: [FileKind: [AutoSortDecision]] = [:]
        for item in filed {
            guard let decision = autoSorter.reclassification(
                for: item,
                preferenceRules: snapshot.preferenceRules
            ) else { continue }
            groups[decision.kind, default: []].append(decision)
        }
        guard !groups.isEmpty else { return }

        var moved = 0
        for (kind, group) in groups {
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
                confirmedAt: Date()
            )
            if let outcome = try? await executor.execute(plan: plan, grant: grant) {
                moved += outcome.plan.succeededCount
            }
        }

        guard moved > 0 else { return }
        await refreshFromRepository()
    }

    /// 用户切换自动整理。
    func setAutoSortEnabled(_ enabled: Bool) async {
        updateSettings { $0.autoSortEnabled = enabled }
        if enabled {
            await runAutoSortIfNeeded()
        }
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
        if case let .running(done, total) = analysisState {
            analysisState = .cancelling(done: done, total: total)
        }
        Task { await classifierCoordinator.invalidate() }
    }

    /// 作废分析结果（新扫描、换目录、暂停、清缓存、改偏好、开始执行时调用）。
    private func invalidateAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        analysisCancelFlag.set()
        analysisState = .idle
        analysisIssues.removeAll()
        Task { await classifierCoordinator.invalidate() }
    }

    /// 规则建议展示后，异步补充模型建议。
    ///
    /// 不阻塞界面：扫描完成后立即返回，分析在后台串行进行。
    private func startContentAnalysisIfNeeded() {
        guard settings.contentAnalysisEnabled, !settings.isPaused, let grant else {
            analysisState = .idle
            return
        }

        let candidates = reviewItems.filter {
            ClassificationValidator.isCandidate(item: $0, isBeyondBuffer: composer.isBeyondBuffer($0.file))
        }
        guard !candidates.isEmpty else {
            analysisState = .idle
            return
        }

        analysisCancelFlag.reset()
        analysisIssues.removeAll()
        analysisState = .running(done: 0, total: candidates.count)

        let settingsRev = settingsRevision
        let preferenceRev = preferenceRevision
        let coordinator = classifierCoordinator

        analysisTask = Task { [weak self] in
            // 先确认模型可用，避免让界面显示"分析中"却什么都不做。
            let availability = await coordinator.availability()
            guard let self, !Task.isCancelled else { return }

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
                        guard let self else { return }
                        if case let .failure(failure) = outcome.result {
                            self.analysisIssues[outcome.request.fileID] = failure
                        }
                    }
                },
                isCancelled: { cancelFlag.isSet }
            )

            guard !Task.isCancelled else { return }
            self.analysisState = finalState
            // 注意：不清空 analysisIssues。分析结束后用户仍需看到单项失败原因，
            // 否则失败会变成静默回退。
            await self.refreshFromRepository()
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

    /// 丢弃模型建议并重建规则建议。保留文件、决策与操作历史。
    private func regenerateRulesOnly() async {
        let before = await repository.snapshot()
        let modelSuggestionIDs = before.suggestions
            .filter { $0.source == .model && $0.status == .active }
            .map(\.id)
        if !modelSuggestionIDs.isEmpty {
            try? await repository.updateSuggestionStatus(ids: modelSuggestionIDs, status: .superseded)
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
    private func handleWatchEvent(_ event: WatchEvent) async {
        lastDirectoryEventAt = Date()

        if event.isOwnArchiveChange {
            // 自己的归档操作：只更新界面，不触发新的建议计算。
            await refreshFromRepository()
            return
        }

        guard !settings.isPaused else { return }
        guard !isScanning, !isExecuting else { return }

        // 有变化就重新核对索引。requiresFullRescan 时同样走这一步，
        // 因为完整扫描本来就是幂等的。
        startScan()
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
        await refreshDueItems()
        await maybeSendDigest()
    }

    /// 回到前台／唤醒时补扫离线变化，监视和模型状态都在授权加载后处理。
    func resumeAfterActivation() async {
        guard isBootstrapped else { return }
        await refreshClassifierAvailability()
        await startMaintenance()
        guard grant?.status == .active, !settings.isPaused else { return }
        startScan()
        await checkDuePrompts()
    }

    /// 可能发送摘要提醒。
    ///
    /// 只有：用户开启通知、未暂停、确实有可操作项、且出现新项时才发送。
    private func maybeSendDigest() async {
        guard settings.notificationsEnabled, !settings.isPaused else { return }

        let actionable = reviewItems.filter { $0.suppression == nil }
        let ids = Set(actionable.map(\.id))
        guard !ids.isEmpty else { return }

        let shouldNotify = digestThrottle.shouldNotify(
            lastSentAt: settings.lastDigestAt,
            actionableFileIDs: ids,
            notifiedFileIDs: settings.notifiedFileIDs
        )
        guard shouldNotify else { return }

        await notifications.deliverDigest(count: actionable.count)
        updateSettings { settings in
            settings.lastDigestAt = Date()
            settings.notifiedFileIDs = ids
        }
    }

    /// 暂停／恢复。
    ///
    /// 暂停后停止新扫描、目录监视与提醒；已存在的建议与记录保持不变。
    func setPaused(_ paused: Bool) async {
        updateSettings { $0.isPaused = paused }
        if paused {
            watcher.stop()
            cancelScan()
            invalidateAnalysis()
            dueItems = []
        } else {
            await startMaintenance()
            // 暂停期间可能出现新文件，恢复时立即核对，不能只等待下一条事件。
            startScan()
        }
    }

    /// 用户开启通知时的完整流程：先请求系统授权，再记录意图。
    func setNotificationsEnabled(_ enabled: Bool) async {
        guard enabled else {
            updateSettings { $0.notificationsEnabled = false }
            return
        }

        if let failure = await notifications.requestAuthorization() {
            // 授权失败：不把开关拨成"已开启"。
            updateSettings { $0.notificationsEnabled = false }
            banner = Banner(level: .warning, text: failure)
            return
        }
        updateSettings { settings in
            settings.notificationsEnabled = true
            // 开启时重置节流，让第一条摘要可以尽快发出。
            settings.lastDigestAt = nil
            settings.notifiedFileIDs = []
        }
        await maybeSendDigest()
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
    }

    // MARK: 恢复

    func restore(_ candidate: RestoreCandidate) async {        guard let grant else { return }
        guard let plan = try? await restoreService.makeRestorePlan(candidate: candidate, grant: grant) else {
            banner = Banner(level: .warning, text: "这项记录当前无法恢复。")
            return
        }
        _ = await execute(plan)
    }

    // MARK: 偏好

    func addPreferenceRule(condition: PreferenceCondition, categoryID: String) async {
        let rule = PreferenceRule(
            condition: condition,
            targetCategoryID: categoryID,
            createdAt: Date()
        )
        do {
            try await repository.savePreferenceRule(rule)
            // 偏好变更会改变建议优先级，作废在途分析。
            preferenceRevision += 1
            invalidateAnalysis()
            await refreshFromRepository()
            await regenerateRulesOnly()
            startContentAnalysisIfNeeded()
        } catch {
            banner = Banner(level: .error, text: "没能保存偏好规则。")
        }
    }

    func deletePreferenceRule(id: UUID) async {
        do {
            try await repository.deletePreferenceRule(id: id)
            preferenceRevision += 1
            invalidateAnalysis()
            await refreshFromRepository()
            startContentAnalysisIfNeeded()
        } catch {
            banner = Banner(level: .error, text: "没能删除偏好规则。")
        }
    }

    func setPreferenceRuleEnabled(id: UUID, enabled: Bool) async {
        guard var rule = preferenceRules.first(where: { $0.id == id }) else { return }
        rule.isEnabled = enabled
        try? await repository.savePreferenceRule(rule)
        preferenceRevision += 1
        invalidateAnalysis()
        await refreshFromRepository()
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
            banner = Banner(level: .info, text: "已清除建议缓存。操作记录仍然保留。")
        } catch {
            banner = Banner(level: .error, text: "清除失败。")
        }
    }

    func clearOperationHistory() async {
        do {
            try await repository.clearOperationHistory()
            await refreshFromRepository()
            banner = Banner(level: .info, text: "已清除操作记录，找回入口也随之移除。")
        } catch {
            banner = Banner(level: .error, text: "清除失败。")
        }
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
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 分类器状态

enum ClassifierStatus: Equatable, Sendable {
    case disabled
    case unavailable(reason: String)
    case available
}

// MARK: - 设置持久化

/// 设置存储。默认写 UserDefaults；测试可注入内存实现，避免用例之间互相污染。
protocol SettingsStoring: Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

struct UserDefaultsSettingsStore: SettingsStoring {
    private let key = "TidyMac.AppSettings.v1"

    func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return .default
        }
        return decoded
    }

    func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// 测试用。不写 UserDefaults，用例之间完全隔离。
final class InMemorySettingsStore: SettingsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings

    init(_ initial: AppSettings = .default) {
        value = initial
    }

    func load() -> AppSettings {
        lock.withLock { value }
    }

    func save(_ settings: AppSettings) {
        lock.withLock { value = settings }
    }
}

enum SettingsStore {
    static func load() -> AppSettings {
        UserDefaultsSettingsStore().load()
    }

    static func save(_ settings: AppSettings) {
        UserDefaultsSettingsStore().save(settings)
    }
}

extension AppSettings {}
