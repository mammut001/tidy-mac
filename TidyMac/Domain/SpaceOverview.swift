import Foundation

// 清理窗口的「概览」：磁盘一共多大、用了多少、空间都在哪，以及现在能腾出多少。
//
// 规矩：
// 1. 概览只读：只列举和计算大小，从不移动任何东西。真正清理要到各自的页里勾选确认。
// 2. 别的 App 的数据（~/Library/Containers 等）由系统保护，读它会弹窗问你，所以不进去量，
//    记作「未测量」，算进「系统、App 和其他」。
// 3. 不跟随符号链接，不重复计算（~/Library 拆成它的子文件夹，自己不再算一份）。

/// 启动磁盘的容量。
struct DiskCapacity: Codable, Sendable, Equatable {
    let total: Int64
    /// 现在就空着的。
    let available: Int64
    /// 系统需要时会自动腾出来的（例如 iCloud 已上传的本地副本、快照）。不一定有。
    let purgeable: Int64

    var used: Int64 { max(0, total - available) }

    /// 读取启动磁盘的容量。沙盒里也能读。
    static func current(volume: URL = URL(fileURLWithPath: "/")) -> DiskCapacity? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? volume.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return nil }
        let available = Int64(values.volumeAvailableCapacity ?? 0)
        let important = values.volumeAvailableCapacityForImportantUsage ?? available
        return DiskCapacity(total: Int64(total), available: available, purgeable: max(0, important - available))
    }
}

/// 个人文件夹里的一项（「Documents」「Library/Developer」「.npm」）。
struct SpaceItem: Codable, Sendable, Identifiable, Equatable {
    /// 相对个人文件夹的路径，也是唯一 ID。
    var id: String { homeRelativePath }
    let homeRelativePath: String
    let size: Int64
}

/// 空间分布：个人文件夹里各个大文件夹各占多少。
struct SpaceBreakdown: Codable, Sendable, Equatable {
    var items: [SpaceItem]
    /// 没有进去量的位置（系统保护）。
    var unmeasured: [String]
    var measuredAt: Date

    static let empty = SpaceBreakdown(items: [], unmeasured: [], measuredAt: .distantPast)

    var measuredTotal: Int64 { items.reduce(0) { $0 + $1.size } }

    /// 从大到小，只留够大的（小的合成一项「其他」由界面处理）。
    func largest(_ count: Int, atLeast minimum: Int64) -> [SpaceItem] {
        Array(items.filter { $0.size >= minimum }.sorted { $0.size > $1.size }.prefix(count))
    }
}

/// 概览上的一个数字来源：哪一页、多少、默认是否算作「可以放心腾出」。
struct ReclaimableSummary: Sendable, Equatable {
    /// 理由充分、算建议项的：放心清理就能腾出。
    var safe: Int64 = 0
    /// 列出来了但要你自己判断的（不算建议项、或对应 App 正在运行）。
    var review: Int64 = 0
    /// 只给建议、要用官方命令处理的（模拟器设备等）。
    var advisory: Int64 = 0

    var total: Int64 { safe + review + advisory }

    static func + (lhs: ReclaimableSummary, rhs: ReclaimableSummary) -> ReclaimableSummary {
        ReclaimableSummary(safe: lhs.safe + rhs.safe, review: lhs.review + rhs.review, advisory: lhs.advisory + rhs.advisory)
    }
}

extension DevCleanupReport {
    /// 开发者空间的可腾出空间。只算可清理项和「只给建议」项；受保护的永远不算。
    var reclaimable: ReclaimableSummary {
        var summary = ReclaimableSummary()
        for candidate in candidates {
            if candidate.isPreselected { summary.safe += candidate.size } else { summary.review += candidate.size }
        }
        // 不算大小的（模拟器设备，见 DevCleanup.swift 规则 10）不算进来。
        for notice in notices where !notice.isProtected && notice.measuresSize {
            summary.advisory += notice.size ?? 0
        }
        return summary
    }

    /// 某一组的可清理大小。
    func size(of group: DevCandidate.Group) -> Int64 {
        candidates.filter { $0.group == group }.reduce(0) { $0 + $1.size }
    }
}

extension CleanupReport {
    var reclaimable: ReclaimableSummary {
        let safeIDs = preselectedIDs
        let safe = totalSize(of: safeIDs)
        let all = totalSize(of: Set(candidates.map(\.id)))
        return ReclaimableSummary(safe: safe, review: all - safe, advisory: 0)
    }
}

/// 定时检查的频率。
enum CleanupCheckSchedule: String, CaseIterable, Codable, Sendable, Identifiable {
    case off, daily, weekly

    var id: String { rawValue }

    var interval: TimeInterval? {
        switch self {
        case .off: nil
        case .daily: 86_400
        case .weekly: 7 * 86_400
        }
    }

    /// 上次检查在 `last`，现在 `now` 是否该检查了。
    func isDue(last: Date, now: Date) -> Bool {
        guard let interval else { return false }
        return now.timeIntervalSince(last) >= interval
    }
}
