import Foundation

/// 恢复能力边界。
///
/// 产品文案必须写"查看与恢复"，不能承诺"任何操作永久可撤销"。
/// 恢复失败的原因要说清楚，不能虚报成功。
enum RestoreAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)

    var isAvailable: Bool { self == .available }
}

struct RestorePlanUnavailable: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

struct RestoreCandidate: Identifiable, Sendable {
    var record: OperationRecord
    var displayName: String
    var currentRelativePath: String
    var originalRelativePath: String
    var availability: RestoreAvailability
    /// 归档位置的文件已经不见了（被移动、改名或删除）。「现在在哪」据此跳过它。
    var isSourceMissing: Bool = false
    /// 这条记录已经被恢复过（不是「出了问题不能恢复」）。「恢复这一批」的统计据此不把它算成失败。
    var isAlreadyRestored: Bool = false

    var id: UUID { record.id }
}

/// 恢复服务。
///
/// 只在条件成立时执行：文件仍存在且仍是当初那一份（身份一致）、权限有效、原位置可用、没有同名冲突。
actor RestoreService {
    private let repository: any Repository
    private let access: any DirectoryAccessing
    private let executor: OperationExecutor
    private let clock: any DateProviding

    init(
        repository: any Repository,
        access: any DirectoryAccessing,
        executor: OperationExecutor,
        clock: any DateProviding = SystemDateProvider()
    ) {
        self.repository = repository
        self.access = access
        self.executor = executor
        self.clock = clock
    }

    /// 列出可查看的历史记录，并标注每项是否能尝试恢复。
    func restoreCandidates() async -> [RestoreCandidate] {
        let snapshot = await repository.snapshot()
        return restoreCandidates(
            for: snapshot.records.sorted { $0.recordedAt > $1.recordedAt },
            grants: snapshot.grants
        )
    }

    /// 界面传入同一次刷新中已经筛选、排序的记录，保留原顺序。
    func restoreCandidates(for records: [OperationRecord], grants: [DirectoryGrant]) -> [RestoreCandidate] {
        var candidates: [RestoreCandidate] = []
        let grantsByID = Dictionary(grants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let restoredIDs = Set(records.compactMap { record in
            record.status == .succeeded ? record.restoresRecordID : nil
        })
        // 每个授权只解析一次书签、只开一次访问会话。以前每条记录都重新解析一遍，
        // 而界面每次刷新都要重算全部候选，历史记录一多就会拖慢整个应用。
        let sessions = GrantSessionCache(access: access)
        defer { sessions.endAll() }

        for record in records {
            guard record.status == .succeeded else { continue }
            guard let grant = grantsByID[record.grantID] else {
                candidates.append(RestoreCandidate(
                    record: record,
                    displayName: record.originalDisplayName,
                    currentRelativePath: record.currentRelativePath ?? record.originalRelativePath,
                    originalRelativePath: record.originalRelativePath,
                    availability: .unavailable(reason: String(localized: "目录授权已移除"))
                ))
                continue
            }

            let candidate = evaluate(record: record, grant: grant, restoredIDs: restoredIDs, sessions: sessions)
            candidates.append(candidate)
        }
        return candidates
    }

    /// 一次 `restoreCandidates()` 调用内，每个授权只开一次访问会话。
    private final class GrantSessionCache {
        private let access: any DirectoryAccessing
        private var sessions: [UUID: GrantAccess?] = [:]

        init(access: any DirectoryAccessing) {
            self.access = access
        }

        func access(for grant: DirectoryGrant) -> GrantAccess? {
            if let cached = sessions[grant.id] { return cached }
            let opened = try? access.beginAccess(grant: grant)
            sessions[grant.id] = .some(opened)
            return opened
        }

        func endAll() {
            for case let session? in sessions.values { session.end() }
            sessions.removeAll()
        }
    }

    private func evaluate(
        record: OperationRecord,
        grant: DirectoryGrant,
        restoredIDs: Set<UUID>,
        sessions: GrantSessionCache
    ) -> RestoreCandidate {
        let currentPath = record.currentRelativePath ?? record.originalRelativePath
        let base = RestoreCandidate(
            record: record,
            displayName: record.originalDisplayName,
            currentRelativePath: currentPath,
            originalRelativePath: record.originalRelativePath,
            availability: .available
        )

        guard record.action == .archive || record.action == .trash else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "这是恢复记录，不需要再次恢复"))
            )
        }

        // 已经恢复过的记录不再提供重复恢复。
        if restoredIDs.contains(record.id) {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "这份文件已经恢复过")),
                isAlreadyRestored: true
            )
        }

        if record.action == .trash {
            return evaluateTrashRestore(record: record, grant: grant, sessions: sessions)
        }

        guard record.resultingRelativePath != nil else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "没有记录归档后的位置"))
            )
        }

        guard let grantAccess = sessions.access(for: grant) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "需要重新授权目录"))
            )
        }

        let root = grantAccess.rootURL
        guard let sourceURL = try? PathSafety.resolve(relative: currentPath, under: root),
              (try? PathSafety.ensureNoSymbolicLinkInParents(of: sourceURL, under: root)) != nil,
              FileManager.default.fileExists(atPath: sourceURL.path)
        else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "文件已不在原归档位置")),
                isSourceMissing: true
            )
        }

        guard let targetURL = try? PathSafety.resolve(relative: record.originalRelativePath, under: root),
              (try? PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root, allowMissingParents: true)) != nil else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "原位置不在授权范围内"))
            )
        }

        if (try? FileInspection.fileType(at: targetURL)) != nil {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "原位置已有同名文件，不会覆盖"))
            )
        }

        // 与执行器同一套判断（FileIdentityCheck）：身份一致就是当初归档的那一份，即使之后被原地编辑过
        // 也能移回原处；身份不同说明已被替换，不提供恢复并说明原因。
        // 旧记录可能没有 versionAfter，回退到 versionBefore（重命名不改 inode），与恢复计划的预期版本一致。
        if let issue = FileIdentityCheck.issue(
            at: sourceURL,
            expected: record.versionAfter ?? record.versionBefore,
            allowDirectory: record.isDirectory
        ) {
            let reason: String
            var sourceMissing = false
            switch issue {
            case .sourceChanged:
                reason = String(localized: "归档位置的文件已被替换或外部改动，不是当初归档的那一份，请在 Finder 中处理")
            case .notRegularFile:
                reason = String(localized: "归档位置已不是普通文件")
            case .sourceMissing:
                reason = String(localized: "文件已不在原归档位置")
                sourceMissing = true
            default:
                reason = String(localized: "无法确认文件身份")
            }
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: reason),
                isSourceMissing: sourceMissing
            )
        }

        return base
    }

    /// 废纸篓恢复的条件检查。
    ///
    /// M0 实测：沙盒应用重启后可通过书签读取废纸篓文件。
    /// 但废纸篓被清空后书签同样失效，因此仍按条件判断，不承诺永久可撤销。
    private func evaluateTrashRestore(
        record: OperationRecord,
        grant: DirectoryGrant,
        sessions: GrantSessionCache
    ) -> RestoreCandidate {
        let base = RestoreCandidate(
            record: record,
            displayName: record.originalDisplayName,
            currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
            originalRelativePath: record.originalRelativePath,
            availability: .available
        )

        guard let trashURL = Self.resolveBookmark(record.trashBookmark) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "没有记录到可访问的废纸篓位置，请在 Finder 中恢复"))
            )
        }

        let started = trashURL.startAccessingSecurityScopedResource()
        let exists = FileManager.default.fileExists(atPath: trashURL.path)
        // 书签按路径优先解析：废纸篓清空后又落进一个同名文件，书签会解析到那个文件（isStale 为真）。
        // 与执行器一样，无论 isStale 与否都核对身份。
        let identityIssue = exists
            ? FileIdentityCheck.issue(
                at: trashURL,
                expected: record.versionAfter ?? record.versionBefore,
                allowDirectory: record.isDirectory
            )
            : nil
        if started { trashURL.stopAccessingSecurityScopedResource() }

        guard exists else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "废纸篓中已找不到这个文件（可能已清空）"))
            )
        }

        if identityIssue != nil {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "废纸篓里这个位置已是另一个同名文件，原文件可能已被清空"))
            )
        }

        // 用户已把文件从废纸篓拿出来（如 Finder「放回原处」或拖到别的目录）时，书签会按 inode 解析到新位置。
        // 此时文件已不在废纸篓中，必须尊重用户放置的位置，不再提供恢复。
        guard Self.isInsideTrash(trashURL) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "文件已不在废纸篓中"))
            )
        }

        guard let grantAccess = sessions.access(for: grant) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "需要重新授权目录"))
            )
        }

        guard let targetURL = try? PathSafety.resolve(
            relative: record.originalRelativePath,
            under: grantAccess.rootURL
        ), (try? PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: grantAccess.rootURL, allowMissingParents: true)) != nil else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "原位置不在授权范围内"))
            )
        }

        if (try? FileInspection.fileType(at: targetURL)) != nil {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: String(localized: "原位置已有同名文件，不会覆盖"))
            )
        }

        return base
    }

    static func isInsideTrash(_ url: URL) -> Bool {
        FileIdentityCheck.isInsideTrash(url)
    }

    private static func resolveBookmark(_ data: Data?) -> URL? {
        guard let data else { return nil }
        var isStale = false
        return try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    /// 为一条记录创建恢复计划。仍需经过执行器复核与记账。
    func makeRestorePlan(
        candidate: RestoreCandidate,
        grant: DirectoryGrant
    ) async throws -> OperationPlan? {
        guard candidate.availability.isAvailable else { return nil }
        let snapshot = await repository.snapshot()
        guard let currentGrant = snapshot.grants.first(where: { $0.id == grant.id }),
              currentGrant.status == .active, currentGrant.rootIdentity == grant.rootIdentity,
              let record = snapshot.records.first(where: { $0.id == candidate.id && $0.grantID == grant.id }),
              record.status == .succeeded else { return nil }

        let restoredIDs = Set(snapshot.records.compactMap { $0.status == .succeeded ? $0.restoresRecordID : nil })
        let sessions = GrantSessionCache(access: access)
        defer { sessions.endAll() }
        let current = evaluate(record: record, grant: currentGrant, restoredIDs: restoredIDs, sessions: sessions)
        if case let .unavailable(reason) = current.availability {
            throw RestorePlanUnavailable(reason: reason)
        }

        let isTrash = record.action == .trash

        let item = OperationItem(
            fileID: record.fileID,
            // 从废纸篓恢复时源在授权根之外，这里仅作记录展示。
            sourceRelativePath: isTrash
                ? (record.resultingTrashPath ?? record.originalRelativePath)
                : current.currentRelativePath,
            targetRelativePath: record.originalRelativePath,
            expectedVersion: record.versionAfter ?? record.versionBefore,
            trashBookmark: isTrash ? record.trashBookmark : nil,
            isDirectory: record.isDirectory
        )

        return OperationPlan(
            grantID: grant.id,
            action: isTrash ? .restoreFromTrash : .restore,
            targetCategoryID: nil,
            restoresRecordID: record.id,
            items: [item],
            status: .confirmed,
            createdAt: clock.now,
            confirmedAt: clock.now
        )
    }
}
