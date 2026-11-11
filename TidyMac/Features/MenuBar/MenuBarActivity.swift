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
            destination = directory.isEmpty ? "根目录" : (directory as NSString).lastPathComponent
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
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        // 固定日历与历法，避免用户改系统区域后出现奇怪的缩写。
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "M月d日"
        return formatter.string(from: date)
    }
}
