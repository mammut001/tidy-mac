import Foundation

/// 单个文件在整理窗口中的呈现状态。
struct ReviewItem: Identifiable, Hashable, Sendable {
    var file: FileRecord
    var suggestion: Suggestion
    /// 用户是否勾选。初始一律为 false。
    var isSelected: Bool
    /// 用户改过的归档类别；nil 表示沿用建议。
    var overriddenCategoryID: String?
    /// 是否被"这次保留""稍后提醒""始终忽略"抑制。
    var suppression: DecisionKind?
    /// 是否被标记为"不自动整理"（恢复过或从分类目录拿回，不影响手动归档）。
    var isNoAutoSort: Bool = false
    /// 当前版本是否有已到期的「这次保留」或「稍后提醒」（自动整理会继续等用户决定）。
    var hasExpiredKeepOrSnooze: Bool = false

    var id: UUID { file.id }

    var effectiveCategoryID: String? {
        overriddenCategoryID ?? suggestion.kind.categoryID
    }

    /// 最终可执行动作。needsReview 与 reviewTemporary 不能被自动归档。
    var effectiveKind: SuggestionKind {
        if let overriddenCategoryID {
            return .archive(categoryID: overriddenCategoryID)
        }
        return suggestion.kind
    }

    var canArchive: Bool {
        effectiveKind.categoryID != nil
    }
}

/// 把扫描结果、建议与用户决策合成为可展示列表。
///
/// 这里集中实现所有时间语义，便于用固定时钟测试：
/// - keep：抑制当前版本建议 7 天，到期重新评估。
/// - snooze：到期回到待检查队列；应用未运行时不承诺准时。
/// - ignore：作用于文件身份，直到撤销；同名替换文件不继承。
struct ReviewComposer: Sendable {
    private let thresholds: AppThresholds
    private let clock: any DateProviding

    init(thresholds: AppThresholds = .default, clock: any DateProviding = SystemDateProvider()) {
        self.thresholds = thresholds
        self.clock = clock
    }

    /// 某个文件当前是否应被抑制。
    ///
    /// 按文件身份筛决策而不是记录 ID：在 Finder 里改名后扫描会给文件一条新记录（新 ID），
    /// 但仍是同一个文件，「这次保留」「稍后提醒」不该因此失效。
    func suppression(for file: FileRecord, decisions: [UserDecision]) -> DecisionKind? {
        suppression(
            for: file,
            fileDecisions: decisions.filter { $0.fileVersion.identity == file.version.identity },
            ignoredIdentities: Self.ignoredIdentities(in: decisions)
        )
    }

    /// 所有「始终忽略」决定覆盖的文件身份。
    ///
    /// 「始终忽略」跟着文件走，而不是跟着某条索引记录走：文件被改名、被拿回顶层、
    /// 恢复到原位后，索引会给它一条新记录（新 ID），但它仍是用户说过「别动」的那个文件。
    static func ignoredIdentities(in decisions: [UserDecision]) -> Set<FileIdentity> {
        Set(decisions.lazy.filter { $0.kind == .ignore }.map(\.fileVersion.identity))
    }

    /// 所有「不自动整理」决定覆盖的文件身份（恢复过或从分类目录拿回来的文件）。
    static func noAutoSortIdentities(in decisions: [UserDecision]) -> Set<FileIdentity> {
        Set(decisions.lazy.filter { $0.kind == .noAutoSort }.map(\.fileVersion.identity))
    }

    /// 选中的文件里还没确定归档类别（既没有建议类别也没有手动指定）的数量。
    static func uncategorizedCount(selected: [ReviewItem], overrides: [UUID: String]) -> Int {
        selected.count { overrides[$0.id] == nil && $0.suggestion.kind.categoryID == nil }
    }

    /// 已按文件筛好决策的版本。`compose` 先按文件分组一次，避免对每个文件都扫一遍全部决策。
    private func suppression(
        for file: FileRecord,
        fileDecisions: [UserDecision],
        ignoredIdentities: Set<FileIdentity>
    ) -> DecisionKind? {
        if ignoredIdentities.contains(file.version.identity) { return .ignore }
        let now = clock.now
        for decision in fileDecisions {
            switch decision.kind {
            case .ignore:
                // ignore 绑定文件身份，身份变化即失效。
                guard decision.fileVersion.identity == file.version.identity else { continue }
                return .ignore
            case .keep:
                // keep 只抑制同一版本；文件改变后旧决策不生效。
                // 用 matches 而不是 ==：旧状态文件的时间有 1 毫秒量级的往返误差。
                guard decision.fileVersion.matches(file.version) else { continue }
                if decision.isActive(at: now) { return .keep }
            case .snooze:
                guard decision.fileVersion.matches(file.version) else { continue }
                if decision.isActive(at: now) { return .snooze }
            case .noAutoSort:
                // noAutoSort 不抑制建议展示，也不阻挡手动归档或清理。
                continue
            }
        }
        return nil
    }

    /// 自动维护是否已过缓冲期。手动整理不受此限制，但界面要标注。
    func isBeyondBuffer(_ file: FileRecord) -> Bool {
        clock.now.timeIntervalSince(file.firstSeenAt) >= thresholds.newFileBufferInterval
    }

    func compose(
        files: [FileRecord],
        suggestions: [Suggestion],
        decisions: [UserDecision],
        grantID: UUID
    ) -> [ReviewItem] {
        // 按文件分组一次。以前对每个文件都线性扫描全部建议与决策，几千个文件时是 O(n²)，
        // 而界面每次刷新都要重算一遍。
        var suggestionsByFile: [UUID: [Suggestion]] = [:]
        for suggestion in suggestions where suggestion.status == .active {
            suggestionsByFile[suggestion.fileID, default: []].append(suggestion)
        }
        // 按文件身份分组：改名会换一条记录 ID，但保留／稍后仍应跟着这个文件。
        // 版本是否仍一致由下面的 `matches` 复核。
        let decisionsByIdentity = Dictionary(grouping: decisions, by: \.fileVersion.identity)
        let ignored = Self.ignoredIdentities(in: decisions)
        let noAutoSort = Self.noAutoSortIdentities(in: decisions)

        return files
            .filter { $0.grantID == grantID && $0.isPresentAtSource && !$0.isArchived }
            .compactMap { file -> ReviewItem? in
                // 建议必须匹配当前文件版本，否则视为失效。
                guard let suggestion = suggestionsByFile[file.id]?.first(where: {
                    $0.fileVersion.matches(file.version)
                }) else { return nil }

                let fileDecisions = decisionsByIdentity[file.version.identity] ?? []
                let now = clock.now
                let hasExpired = fileDecisions.contains { decision in
                    guard decision.kind == .keep || decision.kind == .snooze else { return false }
                    guard decision.fileVersion.matches(file.version) else { return false }
                    return !decision.isActive(at: now)
                }

                return ReviewItem(
                    file: file,
                    suggestion: suggestion,
                    isSelected: false,
                    overriddenCategoryID: nil,
                    suppression: suppression(
                        for: file,
                        fileDecisions: fileDecisions,
                        ignoredIdentities: ignored
                    ),
                    isNoAutoSort: noAutoSort.contains(file.version.identity),
                    hasExpiredKeepOrSnooze: hasExpired
                )
            }
            .sorted { lhs, rhs in
                if lhs.suggestion.kind.sortRank != rhs.suggestion.kind.sortRank {
                    return lhs.suggestion.kind.sortRank < rhs.suggestion.kind.sortRank
                }
                return lhs.file.displayName.localizedStandardCompare(rhs.file.displayName) == .orderedAscending
            }
    }
}

extension SuggestionKind {
    /// 分组排序：需要判断的排前，安装介质次之，可归档最后。
    var sortRank: Int {
        switch self {
        case .needsReview: 0
        case .reviewTemporary: 1
        case .archive: 2
        }
    }

    var groupTitle: String {
        switch self {
        case .needsReview: String(localized: "需要你判断")
        case .reviewTemporary: String(localized: "安装包与压缩包")
        case .archive: String(localized: "建议归档的资料")
        }
    }
}
