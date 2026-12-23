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
    /// - 之后又被恢复放回原位的文件不算：它已经不在那个文件夹里了
    ///   （与 `Whereabouts.destinations` 同一条规则）。
    static func recent(from records: [OperationRecord], limit: Int = MenuBarActivity.limit) -> [MenuBarActivityRow] {
        let restored = Set(records.lazy.compactMap { record -> UUID? in
            guard record.action.isRestore, record.status == .succeeded else { return nil }
            return record.restoresRecordID
        })
        return records
            .lazy
            .filter { $0.action == .archive && $0.status == .succeeded && !restored.contains($0.id) }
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
    ///
    /// 展开一个几千文件的文件夹时，每行都新建 `DateFormatter` 会明显拖慢窗口，
    /// 因此按「同一天／跨天」复用两个格式化器；地区变了就重新生成格式。
    static func compactTimeText(_ date: Date, now: Date = Date()) -> String {
        let sameDay = Calendar.current.isDate(date, inSameDayAs: now)
        return (sameDay ? timeFormatter : dayFormatter).text(for: date)
    }

    /// 线程安全的格式化器缓存。`DateFormatter` 不是线程安全的，所以调用时加锁。
    private final class CachedFormatter: @unchecked Sendable {
        private let lock = NSLock()
        private let template: String?
        private var formatter: DateFormatter
        private var locale: Locale

        init(template: String?, fixedFormat: String? = nil) {
            self.template = template
            let formatter = DateFormatter()
            formatter.locale = Locale.autoupdatingCurrent
            // 固定日历与历法，避免用户改系统区域后出现奇怪的缩写。
            formatter.calendar = Calendar(identifier: .gregorian)
            if let fixedFormat { formatter.dateFormat = fixedFormat }
            if let template { formatter.setLocalizedDateFormatFromTemplate(template) }
            self.formatter = formatter
            self.locale = formatter.locale
        }

        func text(for date: Date) -> String {
            lock.withLock {
                let current = Locale.autoupdatingCurrent
                if current != locale {
                    // 用户中途改了地区：模板派生的格式必须按新地区重新生成。
                    locale = current
                    formatter.locale = current
                    if let template { formatter.setLocalizedDateFormatFromTemplate(template) }
                }
                return formatter.string(from: date)
            }
        }
    }

    private static let timeFormatter = CachedFormatter(template: nil, fixedFormat: "HH:mm")
    /// 按用户区域排列月日（中文仍是「M月d日」）。
    private static let dayFormatter = CachedFormatter(template: "MMMd")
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

/// 菜单栏面板里「目录与待办」一块该显示什么。
///
/// 只有在目录能访问、记录可用、最近一次扫描正常完成时，才能说「暂时没有需要处理的项目」。
/// 否则空列表只代表「不知道」，绝不能显示成绿色的「一切正常」（与下载目录清理页同一条规矩）。
struct MenuBarStatusContent: Equatable {
    enum Notice: Equatable {
        /// 目录授权失效或被拒绝。
        case grantUnavailable
        /// 记录无法保存，文件操作暂不可用；附带原因文字。
        case storageIssue(String)
        /// 最近一次扫描出错。
        case scanFailed
        /// 最近一次扫描被取消。
        case scanCancelled
        /// 这个目录还没有完成过一次扫描（例如授权时维护已暂停）：空列表只代表「还没查过」。
        case notScannedYet
    }

    enum Headline: Equatable {
        case count(Int)
        /// 确认没有需要处理的项目。
        case clean
        /// 无法确认有没有。
        case unknown
    }

    var notice: Notice?
    var headline: Headline

    static func resolve(
        grant: DirectoryGrant?,
        storageIssue: String?,
        lastScanIssue: AppModel.ScanIssue?,
        reviewable: Int,
        hasCompletedScan: Bool = true,
        isScanning: Bool = false
    ) -> MenuBarStatusContent {
        guard let grant else { return MenuBarStatusContent(notice: nil, headline: .unknown) }
        // 目录进不去：旧列表可能早已过时，连数量也不展示。
        if grant.status != .active {
            return MenuBarStatusContent(notice: .grantUnavailable, headline: .unknown)
        }
        let notice: Notice? = if let storageIssue {
            .storageIssue(storageIssue)
        } else if lastScanIssue == .failed {
            .scanFailed
        } else if lastScanIssue == .cancelled {
            .scanCancelled
        } else if reviewable == 0, !hasCompletedScan, !isScanning {
            // 一次都没扫完就空着：不能当成「检查过了，没问题」。有条目时不必提醒，数量本身不是结论。
            .notScannedYet
        } else {
            nil
        }
        if reviewable > 0 { return MenuBarStatusContent(notice: notice, headline: .count(reviewable)) }
        return MenuBarStatusContent(notice: notice, headline: notice == nil ? .clean : .unknown)
    }

    @MainActor
    static func from(_ model: AppModel) -> MenuBarStatusContent {
        resolve(
            grant: model.grant,
            storageIssue: model.storageIssue,
            lastScanIssue: model.lastScanIssue,
            reviewable: model.overview.reviewable,
            hasCompletedScan: model.grant.map { model.lastCompletedScanGrantID == $0.id } ?? false,
            isScanning: model.isScanning
        )
    }
}

/// 整理窗口里「没有文件可显示」时该说什么。
///
/// 空列表只有在目录能访问、记录可用、最近一次扫描正常完成时才是「没有需要处理的项目」；
/// 否则只代表「不知道」，不能显示成绿色对勾（与菜单栏面板、下载目录清理页同一条规矩）。
enum ReviewEmptyState: Equatable {
    /// 还没有选目录。
    case noGrant
    /// 目录授权失效或被拒绝：需要重新授权。
    case grantUnavailable
    /// 无法确认有没有：扫描失败、被取消，或记录不可用。
    case unconfirmed(MenuBarStatusContent.Notice)
    /// 确认没有需要处理的项目。
    case clean

    /// 当前空状态是否提供「重新检查」按钮。只读模式下 `startScan()` 直接返回，不放死按钮。
    var showsRecheckButton: Bool {
        switch self {
        case .unconfirmed(.scanFailed), .unconfirmed(.scanCancelled), .unconfirmed(.notScannedYet): true
        case .noGrant, .grantUnavailable, .unconfirmed(.grantUnavailable), .unconfirmed(.storageIssue), .clean: false
        }
    }

    static func resolve(
        grant: DirectoryGrant?,
        storageIssue: String?,
        lastScanIssue: AppModel.ScanIssue?,
        hasCompletedScan: Bool = true,
        isScanning: Bool = false
    ) -> ReviewEmptyState {
        guard grant != nil else { return .noGrant }
        let content = MenuBarStatusContent.resolve(
            grant: grant,
            storageIssue: storageIssue,
            lastScanIssue: lastScanIssue,
            reviewable: 0,
            hasCompletedScan: hasCompletedScan,
            isScanning: isScanning
        )
        switch content.notice {
        case .grantUnavailable: return .grantUnavailable
        case let notice?: return .unconfirmed(notice)
        case nil: return .clean
        }
    }

    @MainActor
    static func from(_ model: AppModel) -> ReviewEmptyState {
        resolve(
            grant: model.grant,
            storageIssue: model.storageIssue,
            lastScanIssue: model.lastScanIssue,
            hasCompletedScan: model.grant.map { model.lastCompletedScanGrantID == $0.id } ?? false,
            isScanning: model.isScanning
        )
    }
}
