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

    var settings: AppSettings

    /// 扫描／执行等耗时操作的进行状态。
    private(set) var isScanning = false
    private(set) var scanProgress = 0
    private(set) var isExecuting = false
    private(set) var executionProgress: (done: Int, total: Int) = (0, 0)

    /// 用户可见的错误与提示。
    var banner: Banner?

    /// 分类器状态（M4 接入后使用）。
    private(set) var classifierStatus: ClassifierStatus = .disabled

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
        thresholds: AppThresholds = .default
    ) {
        self.repository = repository
        self.access = access
        self.thresholds = thresholds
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
        self.settings = SettingsStore.load()

        Task { await bootstrap() }
    }

    /// 启动流程：读取授权、核对未完成操作、加载历史。
    func bootstrap() async {
        let snapshot = await repository.snapshot()
        grant = snapshot.grants.first
        settings = SettingsStore.load()
        settings.isPaused = settings.isPaused

        // 先核对上次中断的计划，不能让用户看到"成功"的假象。
        _ = await reconciliation.reconcilePendingWork()
        await refreshFromRepository()

        if pendingReconciliationCount > 0 {
            banner = Banner(
                level: .warning,
                text: "有 \(pendingReconciliationCount) 项上次未完成的操作需要核对，请查看记录。"
            )
        }
    }


    // MARK: 授权

    /// 用户通过系统目录选择器授权。
    ///
    /// 只有 `NSOpenPanel.runModal()` 返回 `.OK` 才会走到这里，
    /// 也就是说授权必然来自一次真实的目录选择。代码中没有任何自动授权路径。
    func authorize(url: URL) async {
        do {
            let newGrant = try BookmarkDirectoryAccess().makeGrant(for: url, clock: SystemDateProvider())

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
        } catch {
            banner = Banner(level: .error, text: "无法保存对该目录的访问权限，请重新选择。")
        }
    }

    func removeGrant() async {
        guard let grant else { return }
        uiAccess?.end()
        uiAccess = nil
        try? await repository.removeGrant(id: grant.id)
        self.grant = nil
        reviewItems = []
        records = []
        restoreCandidates = []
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
        guard !isScanning else { return }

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
            // 注意：不把建议状态改成 dismissed。
            // 「始终忽略」是决策，不是删除建议；条目要留在列表里（带"已忽略"标记），
            // 否则用户无法在设置或列表里撤销。抑制逻辑由 ReviewComposer 处理。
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
    }

    /// 窗口以 ID 集合保存勾选状态，不能依赖 ReviewItem 初始为 false 的 isSelected。
    /// 同一入口同时用于归档和废纸篓，避免 UI 和执行计划维护两份不同的选择状态。
    func makePlan(
        action: OperationAction,
        selectedIDs: Set<UUID>,
        categoryOverrides: [UUID: String] = [:]
    ) throws -> OperationPlan {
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
                      let category = ArchiveCategories.category(id: effectiveCategory)
                else { throw PlanError.missingCategory }

                resolvedCategories.insert(effectiveCategory)
                let target = [
                    ArchiveCategories.archiveRootName,
                    category.directoryName,
                    item.file.displayName,
                ].joined(separator: "/")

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

    /// 用户在确认对话框中明确批准后调用。
    func execute(_ plan: OperationPlan) async -> ExecutionOutcome? {
        guard let grant else { return nil }
        guard !isExecuting else { return nil }

        isExecuting = true
        executionProgress = (0, plan.items.count)
        defer { isExecuting = false }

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

            if plan.action.isRestore, outcome.plan.succeededCount > 0 {
                // 恢复会产生新文件版本，重扫后才能给该版本生成可执行的新建议。
                startScan()
            }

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

    // MARK: 恢复

    func restore(_ candidate: RestoreCandidate) async {
        guard let grant else { return }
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
            await refreshFromRepository()
        } catch {
            banner = Banner(level: .error, text: "没能保存偏好规则。")
        }
    }

    func deletePreferenceRule(id: UUID) async {
        do {
            try await repository.deletePreferenceRule(id: id)
            await refreshFromRepository()
        } catch {
            banner = Banner(level: .error, text: "没能删除偏好规则。")
        }
    }

    func setPreferenceRuleEnabled(id: UUID, enabled: Bool) async {
        guard var rule = preferenceRules.first(where: { $0.id == id }) else { return }
        rule.isEnabled = enabled
        try? await repository.savePreferenceRule(rule)
        await refreshFromRepository()
    }

    // MARK: 设置

    func updateSettings(_ transform: (inout AppSettings) -> Void) {
        var updated = settings
        transform(&updated)
        settings = updated
        SettingsStore.save(updated)
    }

    func clearSuggestionCache() async {
        do {
            try await repository.clearSuggestionCache()
            await refreshFromRepository()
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

enum SettingsStore {
    private static let key = "TidyMac.AppSettings.v1"

    static func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return .default
        }
        return decoded
    }

    static func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

extension AppSettings {}
