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

struct RestoreCandidate: Identifiable, Sendable {
    var record: OperationRecord
    var displayName: String
    var currentRelativePath: String
    var originalRelativePath: String
    var availability: RestoreAvailability

    var id: UUID { record.id }
}

/// 恢复服务。
///
/// 只在条件成立时执行：文件仍存在、权限有效、原位置可用、没有同名冲突。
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
        var candidates: [RestoreCandidate] = []

        for record in snapshot.records.sorted(by: { $0.recordedAt > $1.recordedAt }) {
            guard record.status == .succeeded else { continue }
            guard let grant = snapshot.grants.first(where: { $0.id == record.grantID }) else {
                candidates.append(RestoreCandidate(
                    record: record,
                    displayName: record.originalDisplayName,
                    currentRelativePath: record.currentRelativePath ?? record.originalRelativePath,
                    originalRelativePath: record.originalRelativePath,
                    availability: .unavailable(reason: "目录授权已移除")
                ))
                continue
            }

            let candidate = evaluate(record: record, grant: grant, snapshot: snapshot)
            candidates.append(candidate)
        }
        return candidates
    }

    private func evaluate(
        record: OperationRecord,
        grant: DirectoryGrant,
        snapshot: RepositorySnapshot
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
                availability: .unavailable(reason: "这是恢复记录，不需要再次恢复")
            )
        }

        // 已经恢复过的记录不再提供重复恢复。
        if snapshot.records.contains(where: {
            $0.restoresRecordID == record.id && $0.status == .succeeded
        }) {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "这份文件已经恢复过")
            )
        }

        if record.action == .trash {
            return evaluateTrashRestore(record: record, grant: grant)
        }

        guard record.resultingRelativePath != nil else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "没有记录归档后的位置")
            )
        }

        guard let grantAccess = try? access.beginAccess(grant: grant) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "需要重新授权目录")
            )
        }
        defer { grantAccess.end() }

        let root = grantAccess.rootURL
        guard let sourceURL = try? PathSafety.resolve(relative: currentPath, under: root),
              FileManager.default.fileExists(atPath: sourceURL.path)
        else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "文件已不在原归档位置")
            )
        }

        guard let targetURL = try? PathSafety.resolve(relative: record.originalRelativePath, under: root) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "原位置不在授权范围内")
            )
        }

        if FileManager.default.fileExists(atPath: targetURL.path) {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "原位置已有同名文件，不会覆盖")
            )
        }

        if let version = try? FileInspection.version(at: sourceURL),
           version.identity != record.versionAfter?.identity,
           let expected = record.versionAfter,
           version.identity != expected.identity {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: currentPath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "文件已被外部改动")
            )
        }

        return base
    }

    /// 废纸篓恢复的条件检查。
    ///
    /// M0 实测：沙盒应用重启后可通过书签读取废纸篓文件。
    /// 但废纸篓被清空后书签同样失效，因此仍按条件判断，不承诺永久可撤销。
    private func evaluateTrashRestore(record: OperationRecord, grant: DirectoryGrant) -> RestoreCandidate {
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
                availability: .unavailable(reason: "没有记录到可访问的废纸篓位置，请在 Finder 中恢复")
            )
        }

        let started = trashURL.startAccessingSecurityScopedResource()
        let exists = FileManager.default.fileExists(atPath: trashURL.path)
        if started { trashURL.stopAccessingSecurityScopedResource() }

        guard exists else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "废纸篓中已找不到这个文件（可能已清空）")
            )
        }

        guard let grantAccess = try? access.beginAccess(grant: grant) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "需要重新授权目录")
            )
        }
        defer { grantAccess.end() }

        guard let targetURL = try? PathSafety.resolve(
            relative: record.originalRelativePath,
            under: grantAccess.rootURL
        ) else {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "原位置不在授权范围内")
            )
        }

        if FileManager.default.fileExists(atPath: targetURL.path) {
            return RestoreCandidate(
                record: record,
                displayName: record.originalDisplayName,
                currentRelativePath: record.resultingTrashPath ?? record.originalRelativePath,
                originalRelativePath: record.originalRelativePath,
                availability: .unavailable(reason: "原位置已有同名文件，不会覆盖")
            )
        }

        return base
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

        let record = candidate.record
        let isTrash = record.action == .trash

        let item = OperationItem(
            fileID: record.fileID,
            // 从废纸篓恢复时源在授权根之外，这里仅作记录展示。
            sourceRelativePath: isTrash
                ? (record.resultingTrashPath ?? record.originalRelativePath)
                : candidate.currentRelativePath,
            targetRelativePath: record.originalRelativePath,
            expectedVersion: record.versionAfter ?? record.versionBefore,
            trashBookmark: isTrash ? record.trashBookmark : nil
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
