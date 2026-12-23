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
    /// - 文件现在已被别的决策抑制（后来的「稍后提醒」「始终忽略」「这次保留」）时不再返回：
    ///   以前只看单条决策，过期的「这次保留」留着，界面就一直说这个文件「已重新进入列表」，
    ///   而它其实被用户后来选的「始终忽略」挡住，根本不在列表里。
    /// - 每个文件最多一条：过期的一条「保留」和一条「稍后提醒」不该算成两项。
    ///
    /// 这里每 60 秒在主线程跑一次，也会在每次扫描、每次决定之后跑。以前对每条过期决策都要
    /// 扫一遍全部决策（5000 条过期决策就是 2500 万次比较，主线程卡住近一秒）。
    /// 现在先按文件身份把「始终忽略」和仍有效的保留／稍后各建一份索引，判断变成常数时间。
    func dueItems(
        files: [FileRecord],
        decisions: [UserDecision],
        grantID: UUID
    ) -> [DueItem] {
        let now = clock.now
        // 按文件身份找现在的记录：在 Finder 里改名后扫描会给文件一条新记录（新 ID），
        // 但仍是同一个文件，到期提醒不能因此消失。
        // 不用 uniqueKeysWithValues：重复身份（同一文件的两条旧记录）会直接崩溃。
        var filesByIdentity: [FileIdentity: FileRecord] = [:]
        for file in files where file.grantID == grantID && file.isPresentAtSource && !file.isArchived {
            filesByIdentity[file.version.identity] = file
        }

        // 一次遍历建好两份索引：按文件身份的忽略，和按文件身份的「仍生效的保留／稍后」版本。
        // 版本比较仍用 `matches`（它带 1 毫秒容差），因此存版本而不是拿版本当键。
        var ignoredIdentities: Set<FileIdentity> = []
        var activeSuppressions: [FileIdentity: [FileVersion]] = [:]
        for decision in decisions {
            switch decision.kind {
            case .ignore:
                ignoredIdentities.insert(decision.fileVersion.identity)
            case .keep, .snooze:
                guard decision.isActive(at: now) else { continue }
                activeSuppressions[decision.fileVersion.identity, default: []]
                    .append(decision.fileVersion)
            case .noAutoSort:
                // noAutoSort 不算抑制：文件仍在列表里，过期的「这次保留」照样该说它回来了。
                continue
            }
        }

        var result: [DueItem] = []
        var reportedFiles: Set<UUID> = []
        for decision in decisions.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let expiresAt = decision.expiresAt else { continue }
            guard expiresAt <= now else { continue }

            guard let file = filesByIdentity[decision.fileVersion.identity] else { continue }
            // 版本必须一致：否则这是旧决策，不该以它为由打扰用户。
            guard decision.fileVersion.matches(file.version) else { continue }
            guard !reportedFiles.contains(file.id) else { continue }
            // 现在有别的决策在抑制这个文件（同一条决策已过期不算）：它不在列表里，别说它回来了。
            let identity = file.version.identity
            if ignoredIdentities.contains(identity) { continue }
            if activeSuppressions[identity]?.contains(where: { $0.matches(file.version) }) == true { continue }

            let kind: DueKind
            switch decision.kind {
            case .keep: kind = .keepExpired(since: expiresAt)
            case .snooze: kind = .snoozeExpired(since: expiresAt)
            case .ignore, .noAutoSort: continue
            }

            reportedFiles.insert(file.id)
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

    /// 除了 `excluded` 这一条之外，是否还有决策正在抑制这个文件。
    ///
    /// 与 `ReviewComposer` 的口径一致：ignore 看文件身份，keep／snooze 看版本且未到期。
    /// `noAutoSort` 不算抑制：它只让自动整理跳过这个文件，文件仍显示在列表里，
    /// 过期的「这次保留」照样该说它回来了。
    private func isSuppressed(
        file: FileRecord,
        decisions: [UserDecision],
        excluding excluded: UserDecision,
        at now: Date
    ) -> Bool {
        for decision in decisions where decision.id != excluded.id {
            switch decision.kind {
            case .ignore:
                if decision.fileVersion.identity == file.version.identity { return true }
            case .keep, .snooze:
                guard decision.fileVersion.matches(file.version) else { continue }
                if decision.isActive(at: now) { return true }
            case .noAutoSort:
                continue
            }
        }
        return false
    }

    /// 该文件是否已到期且应重新进入待处理列表。
    func shouldReappear(
        file: FileRecord,
        decisions: [UserDecision]
    ) -> Bool {
        let now = clock.now
        // 同样按文件身份找：改名之后决策记的还是旧记录 ID，但文件没变。
        for decision in decisions where decision.fileVersion.identity == file.version.identity {
            guard let expiresAt = decision.expiresAt else { continue }
            guard expiresAt <= now else { continue }
            guard decision.kind != .ignore, decision.kind != .noAutoSort else { continue }
            // 只有同版本的过期决策代表"该重新看一次"。
            if decision.fileVersion.matches(file.version) {
                return !isSuppressed(file: file, decisions: decisions, excluding: decision, at: now)
            }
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
