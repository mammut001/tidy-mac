import Foundation

/// 到期事项。
///
/// 「稍后提醒」到期后要重新评估，但不直接执行旧建议；
/// 「这次保留」到期后建议重新出现。两者都必须由用户再次确认。
enum DueKind: Sendable, Hashable {
    /// 保留期结束，建议重新进入待处理列表。
    case keepExpired(since: Date)
    /// 稍后提醒到期，需要重新评估。
    case snoozeExpired(since: Date)

    var localizedDescription: String {
        switch self {
        case .keepExpired: String(localized: "保留期结束，建议重新评估")
        case .snoozeExpired: String(localized: "提醒到期，需要重新查看")
        }
    }
}

struct DueItem: Identifiable, Sendable, Hashable {
    let fileID: UUID
    let relativePath: String
    let displayName: String
    let decisionID: UUID
    let kind: DueKind

    var id: UUID { decisionID }
}

/// 到期检查。
///
/// 产品约束（ROADMAP 第 5 节）：
/// - 到期后**重新评估**，不直接执行旧建议。
/// - 应用未运行时不承诺准时通知；恢复运行后补做到期检查。
/// - 旧建议未处理不反复通知。
///
/// 因此这里只负责"哪些决策已到期"，不改文件、不建计划。
struct DueChecker: Sendable {
    private let clock: any DateProviding

    init(clock: any DateProviding = SystemDateProvider()) {
        self.clock = clock
    }

    /// 找出已到期但仍有效抑制的决策。
    ///
    /// 只返回"到期那一刻之前仍在抑制"的项：
    /// - 已过期且对应文件仍是同一版本（版本变了旧决策本来就不生效）。
    /// - ignore 不会到期，永不返回。
    func dueItems(
        files: [FileRecord],
        decisions: [UserDecision],
        grantID: UUID
    ) -> [DueItem] {
        let now = clock.now
        // 不用 uniqueKeysWithValues：重复 ID 会直接崩溃。
        var filesByID: [UUID: FileRecord] = [:]
        for file in files where file.grantID == grantID && file.isPresentAtSource && !file.isArchived {
            filesByID[file.id] = file
        }

        var result: [DueItem] = []
        for decision in decisions {
            guard let expiresAt = decision.expiresAt else { continue }
            guard expiresAt <= now else { continue }

            guard let file = filesByID[decision.fileID] else { continue }
            // 版本必须一致：否则这是旧决策，不该以它为由打扰用户。
            guard decision.fileVersion.matches(file.version) else { continue }

            let kind: DueKind
            switch decision.kind {
            case .keep: kind = .keepExpired(since: expiresAt)
            case .snooze: kind = .snoozeExpired(since: expiresAt)
            case .ignore, .noAutoSort: continue
            }

            result.append(DueItem(
                fileID: file.id,
                relativePath: file.relativePath,
                displayName: file.displayName,
                decisionID: decision.id,
                kind: kind
            ))
        }

        return result.sorted { lhs, rhs in
            lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// 该文件是否已到期且应重新进入待处理列表。
    func shouldReappear(
        file: FileRecord,
        decisions: [UserDecision]
    ) -> Bool {
        let now = clock.now
        for decision in decisions where decision.fileID == file.id {
            guard let expiresAt = decision.expiresAt else { continue }
            guard expiresAt <= now else { continue }
            guard decision.kind != .ignore, decision.kind != .noAutoSort else { continue }
            // 只有同版本的过期决策代表"该重新看一次"。
            if decision.fileVersion.matches(file.version) { return true }
        }
        return false
    }
}

/// 摘要提醒的节流。
///
/// 产品要求：初始方案为每周最多一次，仅在出现新的可操作建议时提醒；
/// 旧建议未处理不反复通知。这里只记录"上次提醒了什么"，
/// 不负责实际发送通知（M5 阶段通知默认关闭）。
struct DigestThrottle: Sendable {
    private let clock: any DateProviding
    private let minimumInterval: TimeInterval

    init(
        clock: any DateProviding = SystemDateProvider(),
        minimumInterval: TimeInterval = 7 * 86_400
    ) {
        self.clock = clock
        self.minimumInterval = minimumInterval
    }

    /// 是否应当发出摘要。
    ///
    /// - Parameters:
    ///   - lastSentAt: 上次摘要时间（nil 表示从未发送）。
    ///   - actionableFileIDs: 当前可操作的文件集合。
    ///   - notifiedFileIDs: 上次摘要已通知过的文件集合。
    func shouldNotify(
        lastSentAt: Date?,
        actionableFileIDs: Set<UUID>,
        notifiedFileIDs: Set<UUID>
    ) -> Bool {
        guard !actionableFileIDs.isEmpty else { return false }

        if let lastSentAt {
            guard clock.now.timeIntervalSince(lastSentAt) >= minimumInterval else { return false }
        }

        // 只有出现"新的"可操作项才提醒；旧建议原样不动不打扰。
        return !actionableFileIDs.isSubset(of: notifiedFileIDs)
    }
}
