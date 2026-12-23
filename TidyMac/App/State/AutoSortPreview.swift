import Foundation

// MARK: - 自动整理预览

/// 开启自动整理前的预览就绪状态。
enum AutoSortPreviewReadiness: Equatable, Sendable {
    case ready
    case paused
    case noActiveGrant
    case scanIncomplete
}

/// 自动整理的当前状态：开启后会立刻移动什么、什么在等时间、什么不会动。
struct AutoSortPreview: Equatable, Sendable {
    /// 已经满足条件、下一次整理会立刻移动的文件，按类别计数。
    var movableNow: [FileKind: Int]
    /// 类型明确、只差「等够时间」的文件数。
    var waitingCount: Int
    /// 其中最早到点的时刻。
    var nextEligibleAt: Date?
    /// 不会自动移动的文件数（认不出类型、或你选择了保留／忽略）。
    var heldBackCount: Int
    /// 开启时还会立刻被纠正（移入安全箱）的已归档文件数：分类目录里文件名看起来敏感的文件。
    /// 这些文件不在顶层，`movableNow` 看不到它们，但开启自动整理时会被搬走，预览必须如实说明。
    var reclassifiedCount: Int = 0
    /// 每个文件各自的情况，整理窗口据此直接告诉你「它什么时候会被整理」或「为什么不会」。
    var fileStatus: [UUID: FileStatus] = [:]
    /// 接下来会被自动整理的文件和它们的去处，最早的在前（`eta` 为 nil 表示下一次整理就走）。
    var upcoming: [UpcomingMove] = []

    struct UpcomingMove: Identifiable, Equatable, Sendable {
        let id: UUID
        let displayName: String
        let kind: FileKind
        let eta: Date?
    }

    enum FileStatus: Equatable, Sendable {
        case movesNow(FileKind)
        case waiting(until: Date)
        case heldBack(reason: String)
    }

    var movableNowCount: Int { movableNow.values.reduce(0, +) }

    /// 开启后立刻会移动的文件总数（顶层文件 + 分类目录里要被纠正的文件）。
    var immediateMoveCount: Int { movableNowCount + reclassifiedCount }

    static let empty = AutoSortPreview(movableNow: [:], waitingCount: 0, nextEligibleAt: nil, heldBackCount: 0)

    /// 按固定顺序的类别摘要，例如「文档 12、图片 3」。
    var movableSummary: String {
        FileKind.allCases
            .compactMap { kind in
                movableNow[kind].map { count in
                    String(localized: "\(kind.displayName) \(count)", comment: "category name and file count, e.g. Documents 12")
                }
            }
            .formatted(.list(type: .and))
    }
}

extension AutoSortPreview {
    /// 把自动整理器对每个文件的判断汇总成预览：现在走、等时间、不会动。
    /// 纯函数，AppModel 只负责取快照并调用自动整理器。
    init(decisions: [AutoSortDecision]) {
        var movable: [FileKind: Int] = [:]
        var waiting = 0
        var next: Date?
        var held = 0
        var statuses: [UUID: FileStatus] = [:]
        var upcoming: [UpcomingMove] = []
        for decision in decisions {
            if decision.shouldMove {
                movable[decision.kind, default: 0] += 1
                statuses[decision.fileID] = .movesNow(decision.kind)
                upcoming.append(.init(id: decision.fileID, displayName: decision.displayName, kind: decision.kind, eta: nil))
            } else if let until = decision.waitUntil {
                waiting += 1
                next = min(next ?? until, until)
                statuses[decision.fileID] = .waiting(until: until)
                if decision.kind.isAutoMovable {
                    upcoming.append(.init(id: decision.fileID, displayName: decision.displayName, kind: decision.kind, eta: until))
                }
            } else {
                held += 1
                statuses[decision.fileID] = .heldBack(reason: decision.reason)
            }
        }
        self.init(
            movableNow: movable,
            waitingCount: waiting,
            nextEligibleAt: next,
            heldBackCount: held,
            fileStatus: statuses,
            upcoming: upcoming.sorted { ($0.eta ?? .distantPast) < ($1.eta ?? .distantPast) }
        )
    }
}
