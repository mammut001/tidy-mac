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
    func suppression(for file: FileRecord, decisions: [UserDecision]) -> DecisionKind? {
        suppression(for: file, fileDecisions: decisions.filter { $0.fileID == file.id })
    }

    /// 已按文件筛好决策的版本。`compose` 先按文件分组一次，避免对每个文件都扫一遍全部决策。
    private func suppression(for file: FileRecord, fileDecisions: [UserDecision]) -> DecisionKind? {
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
        let decisionsByFile = Dictionary(grouping: decisions, by: \.fileID)

        return files
            .filter { $0.grantID == grantID && $0.isPresentAtSource && !$0.isArchived }
            .compactMap { file -> ReviewItem? in
                // 建议必须匹配当前文件版本，否则视为失效。
                guard let suggestion = suggestionsByFile[file.id]?.first(where: {
                    $0.fileVersion.matches(file.version)
                }) else { return nil }

                return ReviewItem(
                    file: file,
                    suggestion: suggestion,
                    isSelected: false,
                    overriddenCategoryID: nil,
                    suppression: suppression(for: file, fileDecisions: decisionsByFile[file.id] ?? [])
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
        case .needsReview: "需要你判断"
        case .reviewTemporary: "安装包与压缩包"
        case .archive: "建议归档的资料"
        }
    }
}
