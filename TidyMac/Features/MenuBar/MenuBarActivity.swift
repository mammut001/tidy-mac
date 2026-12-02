import Foundation

/// 菜单栏「最近整理」一行。
///
/// 从 `OperationRecord` 提取界面需要的最少信息，单独成类型有两个原因：
/// 1. 面板里的过滤与截断规则可以用单元测试固定下来，不用点开界面才发现"最近整理"混进了失败项。
/// 2. 面板视图只负责画，不负责判断哪些记录算"整理过了"。
struct MenuBarActivityRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    /// 结果所在目录名，例如「安全箱」。
    let destinationName: String
    /// 目标类别的图标；类别无法解析时为 nil。
    let systemImage: String
    let relativePath: String
    let at: Date
}

enum MenuBarActivity {
    /// 面板最多展示的条数。
    static let limit = 5

    /// 从全部操作记录里挑出「最近自动整理成功」的那些。
    ///
    /// 只保留成功归档的记录：
    /// - 失败／跳过（重名、文件已变）放进「整理记录」说明原因，
    ///   摆在"最近整理"里会让人以为文件已经归位。
    /// - 只保留 `archive`：废纸篓与恢复不是"整理到某个文件夹"。
    static func recent(from records: [OperationRecord], limit: Int = MenuBarActivity.limit) -> [MenuBarActivityRow] {
        records
            .lazy
            .filter { $0.action == .archive && $0.status == .succeeded }
            .prefix(max(0, limit))
            .map(row(from:))
    }

    static func row(from record: OperationRecord) -> MenuBarActivityRow {
        let kind = record.categoryID.flatMap(FileKind.from(categoryID:))
        let destination: String
        if let kind {
            destination = kind.displayName
        } else if let path = record.resultingRelativePath {
            let directory = (path as NSString).deletingLastPathComponent
            destination = directory.isEmpty ? String(localized: "根目录", comment: "the top level of the managed folder") : (directory as NSString).lastPathComponent
        } else {
            destination = "—"
        }

        return MenuBarActivityRow(
            id: record.id,
            displayName: record.originalDisplayName,
            destinationName: destination,
            systemImage: kind?.systemImage ?? "folder",
            relativePath: record.resultingRelativePath ?? record.originalDisplayName,
            at: record.recordedAt
        )
    }

    /// 面板里的时间要短：同一天只显示时分，跨天显示月-日。
    static func compactTimeText(_ date: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        // 固定日历与历法，避免用户改系统区域后出现奇怪的缩写。
        formatter.calendar = Calendar(identifier: .gregorian)
        if Calendar.current.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
        } else {
            // 按用户区域排列月日（中文仍是「M月d日」）。
            formatter.setLocalizedDateFormatFromTemplate("MMMd")
        }
        return formatter.string(from: date)
    }
}

/// 菜单栏状态图标与头部徽标的纯逻辑映射。
enum MenuBarIconState: Equatable, Sendable {
    case needsAttention(badgeText: String)
    case paused
    case busy
    case autoSorting
    case manualOnly

    var systemImage: String {
        switch self {
        case .needsAttention: "exclamationmark.triangle"
        case .paused: "pause.circle"
        case .busy: "tray.and.arrow.down.fill"
        case .autoSorting: "tray.full.fill"
        case .manualOnly: "tray"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .needsAttention: String(localized: "Tidy Mac 需要处理")
        case .paused: String(localized: "Tidy Mac 已暂停")
        case .busy: String(localized: "Tidy Mac 正在整理")
        case .autoSorting: String(localized: "Tidy Mac 自动整理已开启")
        case .manualOnly: String(localized: "Tidy Mac 仅手动整理")
        }
    }

    var badgeText: String {
        switch self {
        case let .needsAttention(text): text
        case .paused: String(localized: "已暂停", comment: "menu bar badge (short)")
        case .busy: String(localized: "整理中", comment: "menu bar badge (short)")
        case .autoSorting: String(localized: "自动中", comment: "menu bar badge (short): auto-sort on")
        case .manualOnly: String(localized: "仅手动", comment: "menu bar badge (short): manual sorting only")
        }
    }

    var isWarning: Bool {
        if case .needsAttention = self { return true }
        return false
    }

    static func resolve(
        grant: DirectoryGrant?,
        storageIssue: String?,
        pendingReconciliationCount: Int,
        isPaused: Bool,
        isScanning: Bool,
        isExecuting: Bool,
        isAutoSortActive: Bool
    ) -> MenuBarIconState {
        if grant == nil {
            return .needsAttention(badgeText: String(localized: "未选目录", comment: "menu bar badge (short): no folder chosen"))
        }
        if grant?.status != .active {
            return .needsAttention(badgeText: String(localized: "需重新授权", comment: "menu bar badge (short): folder access must be re-granted"))
        }
        if storageIssue != nil || pendingReconciliationCount > 0 {
            return .needsAttention(badgeText: String(localized: "待核对", comment: "menu bar badge (short): records need reconciliation"))
        }
        if isPaused {
            return .paused
        }
        if isScanning || isExecuting {
            return .busy
        }
        if isAutoSortActive {
            return .autoSorting
        }
        return .manualOnly
    }

    @MainActor
    static func from(_ model: AppModel) -> MenuBarIconState {
        resolve(
            grant: model.grant,
            storageIssue: model.storageIssue,
            pendingReconciliationCount: model.pendingReconciliationCount,
            isPaused: model.settings.isPaused,
            isScanning: model.isScanning,
            isExecuting: model.isExecuting,
            isAutoSortActive: model.isAutoSortActive
        )
    }
}
