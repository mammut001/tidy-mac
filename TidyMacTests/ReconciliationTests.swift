import Foundation
import Testing
@testable import TidyMac

@Suite("崩溃核对与恢复")
struct ReconciliationTests {

    // MARK: A09

    @Test("A09 执行后未记账，重启核对补记而不重复移动")
    func reconcileRecordsCompletedMove() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("paper.pdf")
        let version = try FileInspection.version(at: directory.url(name))

        // 模拟：文件已经移入归档目录，但计划仍停在 running 且无操作记录。
        let archiveDir = directory.url("已归档/票据")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url(name), to: archiveDir.appendingPathComponent(name))

        let grant = makeGrant(for: directory)
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: version,
            status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: ArchiveCategories.receipts.id,
            items: [item],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )

        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)

        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        let report = await service.reconcilePendingWork()

        #expect(report.completedRecords == 1)

        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .succeeded)
        // 补记的历史必须可查，且指向实际归档位置。
        #expect(snapshot.records.first?.resultingRelativePath == "已归档/票据/\(name)")
        #expect(snapshot.records.first?.planID == plan.id)
        // 没有重复移动：归档目录里只有一份。
        #expect(directory.exists("已归档/票据/\(name)"))
        #expect(!directory.exists(name))
    }

    @Test("A09 崩溃时文件仍在原位，标记未执行但不自动重放")
    func reconcileMarksUnperformedWithoutReplaying() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("still-here.pdf")
        let version = try FileInspection.version(at: directory.url(name))

        let grant = makeGrant(for: directory)
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: version,
            status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: ArchiveCategories.receipts.id,
            items: [item],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )

        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)

        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        _ = await service.reconcilePendingWork()

        // 文件没有被自动移走。
        #expect(directory.exists(name))
        #expect(!directory.exists("已归档"))

        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .skipped)
        #expect(snapshot.records.isEmpty)
    }

    @Test("A09 源与目标同时存在时标记待核对，不做猜测")
    func reconcileAmbiguousCaseNeedsAttention() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("dup.pdf", contents: "source")
        let version = try FileInspection.version(at: directory.url(name))

        // 归档目录里已有一份同名文件（可能来自更早的一次操作）。
        let archiveDir = directory.url("已归档/票据")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try "other".data(using: .utf8)?.write(to: archiveDir.appendingPathComponent(name))

        let grant = makeGrant(for: directory)
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: version,
            status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: ArchiveCategories.receipts.id,
            items: [item],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )

        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)

        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        let report = await service.reconcilePendingWork()

        #expect(report.needsAttention == 1)
        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .needsReconciliation)
        #expect(snapshot.records.isEmpty)
        // 两边内容都没被改动。
        #expect(directory.contents(of: name) == "source")
        #expect(directory.contents(of: "已归档/票据/\(name)") == "other")
    }

    // MARK: A10

    @Test("A10 归档后可恢复，恢复记录关联原始操作")
    func archiveThenRestore() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("restore-me.pdf", contents: "payload")

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let version = try FileInspection.version(at: directory.url(name))
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: version
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: ArchiveCategories.receipts.id,
            items: [item],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )

        _ = try await executor.execute(plan: plan, grant: grant)
        #expect(directory.exists("已归档/票据/\(name)"))

        let restoreService = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )

        let candidates = await restoreService.restoreCandidates()
        #expect(candidates.count == 1)
        #expect(candidates.first?.availability.isAvailable == true)

        guard let candidate = candidates.first,
              let restorePlan = try await restoreService.makeRestorePlan(candidate: candidate, grant: grant)
        else {
            Issue.record("应当能生成恢复计划")
            return
        }

        let outcome = try await executor.execute(plan: restorePlan, grant: grant)
        // 恢复计划包含 restoresRecordID，可阻止重复恢复。
        #expect(restorePlan.restoresRecordID == candidate.record.id)
        #expect(outcome.plan.items.first?.status == .succeeded)

        #expect(directory.exists(name))
        #expect(directory.contents(of: name) == "payload")
        #expect(!directory.exists("已归档/票据/\(name)"))

        // 恢复后该记录不再列为可恢复。
        let after = await restoreService.restoreCandidates()
        let restored = after.first { $0.record.id == candidate.record.id }
        #expect(restored?.availability.isAvailable == false)
    }

    @Test("A10 重复恢复被阻止")
    func repeatedRestoreIsBlocked() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("once-only.pdf")
        let version = try FileInspection.version(at: directory.url(name))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let archiveRecord = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .archive,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: "已归档/票据/\(name)",
            resultingTrashPath: nil,
            versionBefore: version,
            versionAfter: version,
            categoryID: ArchiveCategories.receipts.id,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(archiveRecord)

        // 模拟已经恢复过一次。
        let restoreRecord = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: archiveRecord.fileID,
            grantID: grant.id,
            action: .restore,
            originalRelativePath: "已归档/票据/\(name)",
            originalDisplayName: name,
            resultingRelativePath: name,
            resultingTrashPath: nil,
            versionBefore: version,
            versionAfter: version,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: Date(),
            restoresRecordID: archiveRecord.id
        )
        try await repository.appendRecord(restoreRecord)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )

        let candidates = await service.restoreCandidates()
        let original = candidates.first { $0.record.id == archiveRecord.id }
        #expect(original?.availability.isAvailable == false)
    }

    // MARK: A11

    @Test("A11 原位置已有同名文件时不提供恢复")
    func restoreBlockedByExistingFile() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("conflict.pdf", contents: "archived")
        let version = try FileInspection.version(at: directory.url(name))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        // 归档位置已有文件。
        try FileManager.default.createDirectory(at: directory.url("已归档/票据"), withIntermediateDirectories: true)
        try "archived".data(using: .utf8)?
            .write(to: directory.url("已归档/票据/\(name)"))
        // 原位置又被用户放了同名文件。
        try "new-one".data(using: .utf8)?.write(to: directory.url(name))

        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .archive,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: "已归档/票据/\(name)",
            resultingTrashPath: nil,
            versionBefore: version,
            versionAfter: version,
            categoryID: ArchiveCategories.receipts.id,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )

        let candidates = await service.restoreCandidates()
        let candidate = candidates.first { $0.record.id == record.id }
        #expect(candidate?.availability.isAvailable == false)
        // 用户的新文件没有被覆盖。
        #expect(directory.contents(of: name) == "new-one")
    }

    @Test("A11 归档文件被外部移走后不承诺恢复")
    func restoreFailsWhenArchivedFileVanished() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("gone.pdf")
        let version = try FileInspection.version(at: directory.url(name))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .archive,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: "已归档/票据/\(name)",
            resultingTrashPath: nil,
            versionBefore: version,
            versionAfter: version,
            categoryID: ArchiveCategories.receipts.id,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )

        let candidates = await service.restoreCandidates()
        let candidate = candidates.first
        #expect(candidate?.availability.isAvailable == false)
        if case let .unavailable(reason) = candidate?.availability {
            #expect(reason.contains("不在"))
        } else {
            Issue.record("应给出不可恢复的具体原因")
        }
    }

    @Test("废纸篓记录没有书签时不提供应用内恢复")
    func trashRecordWithoutBookmarkIsNotRestorable() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("trashed.txt")
        let version = try FileInspection.version(at: directory.url(name))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        // 记录里只有路径、没有可访问书签：不能承诺恢复。
        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .trash,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: nil,
            resultingTrashPath: "/Users/x/.Trash/\(name)",
            trashBookmark: nil,
            versionBefore: version,
            versionAfter: nil,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )
        let candidates = await service.restoreCandidates()
        #expect(candidates.first?.availability.isAvailable == false)
        if case let .unavailable(reason) = candidates.first?.availability {
            #expect(reason.contains("Finder"))
        } else {
            Issue.record("应说明为什么无法恢复")
        }
    }

    @Test("废纸篓恢复：书签有效且同名文件已被清理后可成功恢复")
    func trashRestoreSucceedsWithBookmark() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("recoverable.txt", contents: "payload")
        let version = try FileInspection.version(at: directory.url(name))

        // 真实地把文件移到废纸篓，取得系统返回位置与书签。
        let trashURL = try POSIXFileSystemMutator().moveToTrash(directory.url(name))
        defer { try? FileManager.default.removeItem(at: trashURL) }
        let bookmark = try trashURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .trash,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: nil,
            resultingTrashPath: trashURL.path,
            trashBookmark: bookmark,
            versionBefore: version,
            versionAfter: nil,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            executor: executor
        )

        let candidates = await service.restoreCandidates()
        #expect(candidates.first?.availability.isAvailable == true)

        guard let candidate = candidates.first,
              let plan = try await service.makeRestorePlan(candidate: candidate, grant: grant)
        else {
            Issue.record("应能生成废纸篓恢复计划")
            return
        }
        #expect(plan.action == .restoreFromTrash)

        let outcome = try await executor.execute(plan: plan, grant: grant)
        #expect(outcome.plan.items.first?.status == .succeeded)
        #expect(directory.contents(of: name) == "payload")
    }
}
