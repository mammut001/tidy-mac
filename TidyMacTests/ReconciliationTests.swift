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

    @Test("重启时，已有记录和未开始的条目可在无目录授权时收尾")
    func finalizesKnownItemsWithoutDirectoryAccess() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("untouched.pdf")
        let version = try FileInspection.version(at: directory.url(name))
        let grant = makeGrant(for: directory)
        let date = Date()
        let moved = OperationItem(
            fileID: UUID(), sourceRelativePath: "already.pdf", targetRelativePath: "文档/already.pdf",
            expectedVersion: version, status: .executing
        )
        let waiting = OperationItem(
            fileID: UUID(), sourceRelativePath: name, targetRelativePath: "文档/" + name,
            expectedVersion: version
        )
        let plan = OperationPlan(
            grantID: grant.id, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [moved, waiting], status: .running, createdAt: date, confirmedAt: date
        )
        let record = OperationRecord(
            planID: plan.id, itemID: moved.id, fileID: moved.fileID, grantID: grant.id,
            action: .archive, originalRelativePath: moved.sourceRelativePath, originalDisplayName: "already.pdf",
            resultingRelativePath: moved.targetRelativePath, resultingTrashPath: nil,
            versionBefore: version, versionAfter: version, categoryID: plan.targetCategoryID,
            status: .succeeded, issue: nil, recordedAt: date
        )
        let repository = InMemoryRepository()
        try await repository.savePlan(plan)
        try await repository.appendRecord(record)
        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())

        let report = await service.reconcilePendingWork()
        let snapshot = await repository.snapshot()
        #expect(report.completedRecords == 1)
        #expect(report.markedUnperformed == 1)
        #expect(report.needsAttention == 0)
        #expect(snapshot.plans.first?.items.map(\.status) == [.succeeded, .skipped])
        #expect(snapshot.records == [record])
        #expect(directory.exists(name))
    }

    @MainActor
    @Test("重启核对写入失败时显示错误，之后仍可重新核对")
    func startupReportsFailedReconciliationWrite() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("waiting.pdf")
        let item = OperationItem(
            fileID: UUID(), sourceRelativePath: name, targetRelativePath: "文档/" + name,
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )
        let plan = OperationPlan(
            grantID: directory.grantID, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [item], status: .running, createdAt: Date(), confirmedAt: Date()
        )
        let repository = InMemoryRepository()
        try await repository.savePlan(plan)
        repository.failWrites = true
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(), thresholds: .default,
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()

        #expect(model.banner?.level == .error)
        #expect(model.banner?.text == "上次整理的核对结果未能保存。重新打开 Tidy Mac 后会再次核对。")
        #expect(await repository.snapshot().plans == [plan])

        repository.failWrites = false
        let retry = await model.reconciliation.reconcilePendingWork()
        #expect(!retry.writeFailed)
        #expect(await repository.snapshot().plans.first?.items.first?.status == .skipped)
        #expect(directory.exists(name))
    }

    @Test("归档目标的父目录被替换为符号链接时不补记成功")
    func pendingArchiveDoesNotFollowReplacedParent() async throws {
        let directory = try TestDirectory(); defer { directory.cleanup() }
        let external = try TestDirectory(); defer { external.cleanup() }
        let name = try external.writeFile("original.pdf", contents: "original")
        let version = try FileInspection.version(at: external.url(name))
        try FileManager.default.createSymbolicLink(at: directory.url("文档"), withDestinationURL: external.root)
        let grant = makeGrant(for: directory)
        let item = OperationItem(
            fileID: UUID(), sourceRelativePath: name, targetRelativePath: "文档/" + name,
            expectedVersion: version, status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [item], status: .running, createdAt: Date(), confirmedAt: Date()
        )
        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)
        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())

        let report = await service.reconcilePendingWork()
        let snapshot = await repository.snapshot()
        #expect(report.needsAttention == 1)
        #expect(snapshot.records.isEmpty)
        #expect(snapshot.plans.first?.items.first?.status == .needsReconciliation)
        #expect(external.contents(of: name) == "original")
    }

    @MainActor
    @Test("没有完成记录时，整理记录仍有待核对条目和原授权路径")
    func pendingHistoryEntriesWithoutCompletedRecords() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("pending.pdf")
        var grant = makeGrant(for: directory)
        grant.status = .removed
        let item = OperationItem(
            fileID: UUID(), sourceRelativePath: name, targetRelativePath: "文档/" + name,
            expectedVersion: try FileInspection.version(at: directory.url(name)), status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [item], status: .running, createdAt: Date(), confirmedAt: Date()
        )
        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(), thresholds: .default,
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()

        #expect(model.records.isEmpty)
        #expect(model.pendingReconciliationCount == 1)
        let entry = try #require(model.pendingOperationEntries.first)
        #expect(entry.sourcePath == name)
        #expect(entry.targetPath == item.targetRelativePath)
        #expect(entry.directoryPath == grant.displayPath)
        #expect(entry.issue == .grantUnavailable)
    }

    @MainActor
    @Test("整理记录重新核对只补记当前目录，不移动文件")
    func retryHistoryReconcilesOnlyCurrentGrant() async throws {
        let current = try TestDirectory(); defer { current.cleanup() }
        let other = try TestDirectory(); defer { other.cleanup() }
        let repository = InMemoryRepository()
        let targetPath = "文档/report.pdf"

        func seed(_ directory: TestDirectory, lastVerifiedAt: Date) async throws -> DirectoryGrant {
            var grant = makeGrant(for: directory)
            grant.lastVerifiedAt = lastVerifiedAt
            try await repository.upsertGrant(grant)
            try directory.writeFile("waiting.pdf", contents: "original")
            try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
            let item = OperationItem(
                fileID: UUID(), sourceRelativePath: "report.pdf", targetRelativePath: targetPath,
                expectedVersion: try FileInspection.version(at: directory.url("waiting.pdf")),
                status: .needsReconciliation
            )
            try await repository.savePlan(OperationPlan(
                grantID: grant.id, action: .archive, targetCategoryID: FileKind.documents.categoryID,
                items: [item], status: .running, createdAt: Date(), confirmedAt: Date()
            ))
            return grant
        }

        let otherGrant = try await seed(other, lastVerifiedAt: .distantPast)
        let grant = try await seed(current, lastVerifiedAt: Date())
        var settings = AppSettings.default
        settings.isPaused = true
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(), thresholds: .default,
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        #expect(model.grant?.id == grant.id)
        #expect(model.pendingReconciliationCount == 2)
        #expect(model.canReconcileCurrentDirectory)

        for directory in [current, other] {
            try FileManager.default.moveItem(at: directory.url("waiting.pdf"), to: directory.url(targetPath))
        }
        await model.retryCurrentDirectoryReconciliation()

        #expect(model.records.map(\.grantID) == [grant.id])
        #expect(model.pendingOperationEntries.map(\.grantID) == [otherGrant.id])
        #expect(!model.canReconcileCurrentDirectory)
        #expect(await repository.snapshot().records.count == 1)
        #expect(current.contents(of: targetPath) == "original")
        #expect(other.contents(of: targetPath) == "original")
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
        try FileManager.default.removeItem(at: directory.url(name))
        let archivedVersion = try FileInspection.version(at: directory.url("已归档/票据/\(name)"))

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
            versionAfter: archivedVersion,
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

        let candidate = try #require(await service.restoreCandidates().first { $0.record.id == record.id })
        #expect(candidate.availability.isAvailable)

        // 历史页仍持有可恢复的旧候选，点击时必须重新核对。
        try directory.writeFile(name, contents: "new-one")
        await #expect(throws: RestorePlanUnavailable.self) {
            try await service.makeRestorePlan(candidate: candidate, grant: grant)
        }
        let refreshed = await service.restoreCandidates().first { $0.record.id == record.id }
        #expect(refreshed?.availability == .unavailable(reason: "原位置已有同名文件，不会覆盖"))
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

    // MARK: 审查发现 C7／C8／C29／L1

    @Test("C7 带着待核对项结束的计划，启动时仍会重新核对：补记移动、清掉提示")
    func reconcileRevisitsFinishedPlansWithPendingItems() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)

        // 计划一：自动整理已把 a.pdf 移进 文档/，但记账失败；执行器收尾时把计划存成 completedWithIssues。
        try directory.writeFile("a.pdf", contents: "mine")
        let moved = try FileInspection.version(at: directory.url("a.pdf"))
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url("a.pdf"), to: directory.url("文档/a.pdf"))
        let archiveItem = OperationItem(
            fileID: UUID(), sourceRelativePath: "a.pdf", targetRelativePath: "文档/a.pdf",
            expectedVersion: moved, status: .needsReconciliation, actualRelativePath: "文档/a.pdf"
        )
        let archivePlan = OperationPlan(
            grantID: grant.id, action: .archive, targetCategoryID: "documents", items: [archiveItem],
            status: .completedWithIssues, createdAt: Date(), confirmedAt: Date(), finishedAt: Date(),
            origin: .autoSort, collisionPolicy: .appendSuffix
        )

        // 计划二：旧版本把「移到废纸篓被拒绝」记成结果不明，文件其实还在原处。
        try directory.writeFile("b.txt", contents: "still here")
        let trashItem = OperationItem(
            fileID: UUID(), sourceRelativePath: "b.txt", targetRelativePath: nil,
            expectedVersion: try FileInspection.version(at: directory.url("b.txt")),
            status: .needsReconciliation
        )
        let trashPlan = OperationPlan(
            grantID: grant.id, action: .trash, targetCategoryID: nil, items: [trashItem],
            status: .completedWithIssues, createdAt: Date(), confirmedAt: Date(), finishedAt: Date()
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [archivePlan, trashPlan]
        let repository = InMemoryRepository(seed)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()
        #expect(report.inspectedItems == 2)

        let snapshot = await repository.snapshot()
        // 移动过的文件补上了记录，且保留自动整理的来源。
        #expect(snapshot.records.count == 1)
        let record = try #require(snapshot.records.first)
        #expect(record.resultingRelativePath == "文档/a.pdf")
        #expect(record.origin == .autoSort)
        let archived = try #require(snapshot.plans.first { $0.id == archivePlan.id })
        #expect(archived.items.first?.status == .succeeded)
        #expect(archived.status == .completed)
        // 没有任何条目还停在待核对，启动提示可以消失。
        #expect(snapshot.plans.flatMap(\.items).allSatisfy { $0.status != .needsReconciliation })
        // 没有重放：文件都还在原来的地方。
        #expect(directory.contents(of: "文档/a.pdf") == "mine")
        #expect(directory.contents(of: "b.txt") == "still here")
    }

    @Test("C8 废纸篓原位置换成了另一个同名文件时，不提供也不执行恢复")
    func trashRestoreRejectsDifferentFileAtSameTrashPath() async throws {
        let root = try TestDirectory()
        defer { root.cleanup() }
        // 授权根之外的目录，代替 ~/.Trash；不碰真实废纸篓。
        let fakeTrash = try TestDirectory()
        defer { fakeTrash.cleanup() }

        let name = try fakeTrash.writeFile("invoice.pdf", contents: "original")
        let trashURL = fakeTrash.url(name)
        let original = try FileInspection.version(at: trashURL)
        let bookmark = try trashURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        // 原文件留在别处（保证新文件拿不到同一个 inode），同一路径上落进一个无关的同名文件。
        try FileManager.default.moveItem(at: trashURL, to: fakeTrash.url("elsewhere.pdf"))
        try fakeTrash.writeFile("invoice.pdf", contents: "someone else's file")
        #expect(try FileInspection.version(at: trashURL).identity != original.identity)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: root)
        try await repository.upsertGrant(grant)
        let record = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: grant.id, action: .trash,
            originalRelativePath: "invoice.pdf", originalDisplayName: "invoice.pdf",
            resultingRelativePath: nil, resultingTrashPath: trashURL.path, trashBookmark: bookmark,
            versionBefore: original, versionAfter: original, categoryID: nil,
            status: .succeeded, issue: nil, recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)

        // 界面：不提供恢复，并说明原因。
        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability.isAvailable == false)
        if case let .unavailable(reason) = candidate.availability {
            #expect(reason.contains("另一个"))
        }

        // 执行器：即使绕过界面直接提交计划，也不能把别人的文件搬进来。
        let plan = OperationPlan(
            grantID: grant.id, action: .restoreFromTrash, targetCategoryID: nil, restoresRecordID: record.id,
            items: [OperationItem(
                fileID: record.fileID, sourceRelativePath: trashURL.path, targetRelativePath: "invoice.pdf",
                expectedVersion: original, trashBookmark: bookmark
            )],
            status: .confirmed, createdAt: Date(), confirmedAt: Date()
        )
        let outcome = try await executor.execute(plan: plan, grant: grant)
        #expect(outcome.plan.items.first?.status == .skipped)
        #expect(outcome.plan.items.first?.issue == .sourceChanged)
        #expect(!root.exists("invoice.pdf"))
        #expect(fakeTrash.contents(of: "invoice.pdf") == "someone else's file")
    }

    @Test("C29 归档后被原地编辑的文件仍是同一个文件，可以恢复且内容不丢")
    func inPlaceEditedArchiveCanBeRestored() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("edit-me.txt", contents: "payload")

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let item = OperationItem(
            fileID: UUID(), sourceRelativePath: name, targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )
        let plan = OperationPlan(
            grantID: grant.id, action: .archive, targetCategoryID: ArchiveCategories.receipts.id,
            items: [item], status: .confirmed, createdAt: Date(), confirmedAt: Date()
        )
        _ = try await executor.execute(plan: plan, grant: grant)

        // 原地编辑：inode 不变，大小与修改时间都变了。
        let archived = directory.url("已归档/票据/\(name)")
        let before = try FileInspection.version(at: archived)
        let handle = try FileHandle(forWritingTo: archived)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" edited".utf8))
        try handle.close()
        let edited = try FileInspection.version(at: archived)
        #expect(edited.identity == before.identity)
        #expect(edited.size != before.size)

        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)
        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability.isAvailable)
        let restorePlan = try #require(try await service.makeRestorePlan(candidate: candidate, grant: grant))

        // 以前：界面提供恢复，执行器却每次都以「文件在确认后发生变化」跳过。
        let outcome = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(outcome.plan.items.first?.status == .succeeded)
        #expect(directory.contents(of: name) == "payload edited")
        #expect(!directory.exists("已归档/票据/\(name)"))
        // 恢复记录写的是实际版本。
        let restoreRecord = await repository.snapshot().records.first { $0.action == .restore }
        #expect(restoreRecord?.versionAfter?.size == edited.size)
    }

    @Test("C29 归档位置的文件已被替换（身份不同）时不提供恢复，并说明原因")
    func replacedArchiveIsNotOffered() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("swap.pdf", contents: "archived")
        let version = try FileInspection.version(at: directory.url(name))

        // 归档位置上的文件被另存替换：同名但是另一个 inode。原文件留在别处，保证 inode 不同。
        try FileManager.default.createDirectory(at: directory.url("已归档/票据"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url(name), to: directory.url("kept-original.pdf"))
        try "replacement".data(using: .utf8)?.write(to: directory.url("已归档/票据/\(name)"))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        // 旧记录没有 versionAfter：以前因此完全不核对身份。
        let record = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: grant.id, action: .archive,
            originalRelativePath: name, originalDisplayName: name,
            resultingRelativePath: "已归档/票据/\(name)", resultingTrashPath: nil,
            versionBefore: version, versionAfter: nil, categoryID: ArchiveCategories.receipts.id,
            status: .succeeded, issue: nil, recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)
        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability.isAvailable == false)
        if case let .unavailable(reason) = candidate.availability {
            #expect(reason.contains("替换"))
        } else {
            Issue.record("应说明为什么不能恢复")
        }
        #expect(!directory.exists(name))
    }

    @Test("L1 核对恢复计划：原位置上是另一个同名文件时不补记成功")
    func reconcileRestoreRequiresSameFileAtTarget() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)

        // 被恢复的文件本身挪到了别处（仍存在，保证 inode 不会被新文件复用）。
        try directory.writeFile("keep-a.pdf", contents: "mine-a")
        let mineA = try FileInspection.version(at: directory.url("keep-a.pdf"))
        try directory.writeFile("keep-b.pdf", contents: "mine-b")
        let mineB = try FileInspection.version(at: directory.url("keep-b.pdf"))
        // 原位置上各有一个无关的同名文件。
        try directory.writeFile("a.pdf", contents: "other-a")
        try directory.writeFile("b.pdf", contents: "other-b")

        let restoreItem = OperationItem(
            fileID: UUID(), sourceRelativePath: "文档/a.pdf", targetRelativePath: "a.pdf",
            expectedVersion: mineA, status: .executing
        )
        let restorePlan = OperationPlan(
            grantID: grant.id, action: .restore, targetCategoryID: nil, restoresRecordID: UUID(),
            items: [restoreItem], status: .running, createdAt: Date(), confirmedAt: Date()
        )
        let trashItem = OperationItem(
            fileID: UUID(), sourceRelativePath: "/nowhere/.Trash/b.pdf", targetRelativePath: "b.pdf",
            expectedVersion: mineB, status: .executing, trashBookmark: Data()
        )
        let trashPlan = OperationPlan(
            grantID: grant.id, action: .restoreFromTrash, targetCategoryID: nil, restoresRecordID: UUID(),
            items: [trashItem], status: .running, createdAt: Date(), confirmedAt: Date()
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [restorePlan, trashPlan]
        let repository = InMemoryRepository(seed)
        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()

        #expect(report.needsAttention == 2)
        let snapshot = await repository.snapshot()
        #expect(snapshot.records.isEmpty)
        #expect(snapshot.plans.flatMap(\.items).allSatisfy { $0.status == .needsReconciliation })
        #expect(directory.contents(of: "a.pdf") == "other-a")
        #expect(directory.contents(of: "b.pdf") == "other-b")
    }

    @Test("L1 核对补记的恢复记录带上 restoresRecordID，原记录不再显示可恢复")
    func reconciledRestoreRecordKeepsLink() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)
        try directory.writeFile("c.pdf", contents: "back")
        let version = try FileInspection.version(at: directory.url("c.pdf"))

        // 原始归档记录；文件已经被移回原处（同一个 inode），但恢复没来得及记账。
        let archiveRecord = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: grant.id, action: .archive,
            originalRelativePath: "c.pdf", originalDisplayName: "c.pdf",
            resultingRelativePath: "文档/c.pdf", resultingTrashPath: nil,
            versionBefore: version, versionAfter: version, categoryID: "documents",
            status: .succeeded, issue: nil, recordedAt: Date(), origin: .autoSort
        )
        let item = OperationItem(
            fileID: archiveRecord.fileID, sourceRelativePath: "文档/c.pdf", targetRelativePath: "c.pdf",
            expectedVersion: version, status: .executing
        )
        let plan = OperationPlan(
            grantID: grant.id, action: .restore, targetCategoryID: nil, restoresRecordID: archiveRecord.id,
            items: [item], status: .running, createdAt: Date(), confirmedAt: Date()
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [plan]
        seed.records = [archiveRecord]
        let repository = InMemoryRepository(seed)
        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()
        #expect(report.completedRecords == 1)

        let restored = try #require(await repository.snapshot().records.first { $0.action == .restore })
        #expect(restored.restoresRecordID == archiveRecord.id)
        #expect(restored.resultingRelativePath == "c.pdf")

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)
        let original = await service.restoreCandidates().first { $0.record.id == archiveRecord.id }
        if case let .unavailable(reason) = original?.availability {
            #expect(reason.contains("已经恢复过"))
        } else {
            Issue.record("原记录应显示为已恢复过")
        }
    }

    // MARK: 审查发现 11／12／13

    @Test("F12 归档已落到 actualRelativePath、源位置又出现同名新文件时，核对仍按身份补记成功")
    func reconcileArchiveWithActualRelativePathAndRedownloadedSource() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)

        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/a.pdf", contents: "earlier-file")

        // 原文件被自动整理移到 文档/a (2).pdf，但记账失败；随后浏览器在源位置又下载了一个新的 a.pdf。
        try directory.writeFile("a.pdf", contents: "archived-original")
        let originalVersion = try FileInspection.version(at: directory.url("a.pdf"))
        try FileManager.default.moveItem(at: directory.url("a.pdf"), to: directory.url("文档/a (2).pdf"))
        try directory.writeFile("a.pdf", contents: "new-download")
        #expect(try FileInspection.version(at: directory.url("a.pdf")).identity != originalVersion.identity)

        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "a.pdf",
            targetRelativePath: "文档/a.pdf",
            expectedVersion: originalVersion,
            status: .needsReconciliation,
            actualRelativePath: "文档/a (2).pdf"
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: "documents",
            items: [item],
            status: .completedWithIssues,
            createdAt: Date(),
            confirmedAt: Date(),
            finishedAt: Date(),
            origin: .autoSort,
            collisionPolicy: .appendSuffix
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [plan]
        let repository = InMemoryRepository(seed)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()

        #expect(report.completedRecords == 1)
        #expect(report.markedUnperformed == 0)
        #expect(report.needsAttention == 0)

        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .succeeded)
        #expect(snapshot.plans.first?.status == .completed)
        let record = try #require(snapshot.records.first)
        #expect(record.resultingRelativePath == "文档/a (2).pdf")
        #expect(record.origin == .autoSort)
    }

    @Test("F11 废纸篓条目源位置出现另一个同名新文件时，不会误判为未执行或跳过")
    func reconcileTrashWithDifferentSameNameFileAtSourceStaysAmbiguous() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)

        // 原文件已离开源位置（保存在别处防止 inode 被复用），源位置落入同名新下载。
        try directory.writeFile("report.pdf", contents: "trashed-original")
        let originalVersion = try FileInspection.version(at: directory.url("report.pdf"))
        try FileManager.default.moveItem(at: directory.url("report.pdf"), to: directory.url("kept-original.pdf"))
        try directory.writeFile("report.pdf", contents: "new-download")
        #expect(try FileInspection.version(at: directory.url("report.pdf")).identity != originalVersion.identity)

        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "report.pdf",
            targetRelativePath: nil,
            expectedVersion: originalVersion,
            status: .needsReconciliation
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .trash,
            targetCategoryID: nil,
            items: [item],
            status: .completedWithIssues,
            createdAt: Date(),
            confirmedAt: Date(),
            finishedAt: Date()
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [plan]
        let repository = InMemoryRepository(seed)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()

        #expect(report.markedUnperformed == 0)
        #expect(report.completedRecords == 0)
        #expect(report.needsAttention == 1)

        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .needsReconciliation)
        #expect(snapshot.records.isEmpty)
    }

    @Test("F11 废纸篓条目已记录 .Trash 位置且文件身份一致时，核对补记成功并保留恢复书签")
    func reconcileTrashRecordsKnownTrashLocationWithMatchingIdentity() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let fakeTrashContainer = try TestDirectory()
        defer { fakeTrashContainer.cleanup() }
        let grant = makeGrant(for: directory)

        try directory.writeFile("report.pdf", contents: "in-trash-now")
        let originalVersion = try FileInspection.version(at: directory.url("report.pdf"))

        // 模拟移入带 .Trash 路径段的废纸篓目录并生成书签，同时源位置又下载了同名新文件。
        let trashDir = fakeTrashContainer.url(".Trash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let trashFileURL = trashDir.appendingPathComponent("report.pdf")
        try FileManager.default.moveItem(at: directory.url("report.pdf"), to: trashFileURL)
        let bookmark = try trashFileURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        try directory.writeFile("report.pdf", contents: "new-download")

        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "report.pdf",
            targetRelativePath: nil,
            expectedVersion: originalVersion,
            status: .needsReconciliation,
            actualTrashPath: trashFileURL.path,
            trashBookmark: bookmark
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .trash,
            targetCategoryID: nil,
            items: [item],
            status: .completedWithIssues,
            createdAt: Date(),
            confirmedAt: Date(),
            finishedAt: Date()
        )

        var seed = RepositorySnapshot()
        seed.grants = [grant]
        seed.plans = [plan]
        let repository = InMemoryRepository(seed)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()

        #expect(report.completedRecords == 1)
        #expect(report.markedUnperformed == 0)
        #expect(report.needsAttention == 0)

        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .succeeded)
        #expect(snapshot.plans.first?.status == .completed)
        let record = try #require(snapshot.records.first)
        #expect(record.action == .trash)
        #expect(record.resultingTrashPath == trashFileURL.path)
        #expect(record.trashBookmark == bookmark)
    }

    @Test("崩溃核对支持手动归档的文件夹（isDirectory == true）")
    func reconcileFolderArchiveMove() async throws {
        let directory = try TestDirectory(name: "reconcile-folder-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("Notes"), withIntermediateDirectories: true)
        try directory.writeFile("Notes/memo.txt", contents: "memo")
        let version = try FileInspection.version(at: directory.url("Notes"))

        let targetRoot = directory.url(FolderArchive.directoryName)
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url("Notes"), to: targetRoot.appendingPathComponent("Notes"))

        let grant = makeGrant(for: directory)
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "Notes",
            targetRelativePath: "\(FolderArchive.directoryName)/Notes",
            expectedVersion: version,
            status: .executing,
            isDirectory: true
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FolderArchive.categoryID,
            items: [item],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()
        #expect(report.completedRecords == 1)
        let snapshot = await repository.snapshot()
        #expect(snapshot.plans.first?.items.first?.status == .succeeded)
        #expect(snapshot.records.first?.isDirectory == true)
        #expect(snapshot.records.first?.resultingRelativePath == "\(FolderArchive.directoryName)/Notes")
    }

    @Test("混合类别计划中断后重启核对：补记的每条记录保留各自条目的 categoryID")
    func reconcileMixedCategoryPlanPreservesPerItemCategoryID() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("photo.png", contents: "img")
        try directory.writeFile("doc.pdf", contents: "doc")
        let photoVersion = try FileInspection.version(at: directory.url("photo.png"))
        let docVersion = try FileInspection.version(at: directory.url("doc.pdf"))

        try FileManager.default.createDirectory(at: directory.url(FileKind.images.directoryName), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.url(FileKind.documents.directoryName), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url("photo.png"), to: directory.url("\(FileKind.images.directoryName)/photo.png"))
        try FileManager.default.moveItem(at: directory.url("doc.pdf"), to: directory.url("\(FileKind.documents.directoryName)/doc.pdf"))

        let grant = makeGrant(for: directory)
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: nil,
            items: [
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "photo.png",
                    targetRelativePath: "\(FileKind.images.directoryName)/photo.png",
                    categoryID: FileKind.images.categoryID,
                    expectedVersion: photoVersion,
                    status: .executing
                ),
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "doc.pdf",
                    targetRelativePath: "\(FileKind.documents.directoryName)/doc.pdf",
                    categoryID: FileKind.documents.categoryID,
                    expectedVersion: docVersion,
                    status: .executing
                ),
            ],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )

        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(plan)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()
        #expect(report.completedRecords == 2)

        let records = await repository.snapshot().records
        let byName = Dictionary(uniqueKeysWithValues: records.map { ($0.originalDisplayName, $0) })
        #expect(byName["photo.png"]?.categoryID == FileKind.images.categoryID)
        #expect(byName["doc.pdf"]?.categoryID == FileKind.documents.categoryID)

        let destinations = Whereabouts.destinations(from: records, grantID: grant.id)
        let kindByFolder = Dictionary(uniqueKeysWithValues: destinations.map { ($0.relativePath, $0.kind) })
        #expect(kindByFolder[FileKind.images.directoryName] == .images)
        #expect(kindByFolder[FileKind.documents.directoryName] == .documents)
    }

    @Test("旧版计划的条目缺少 categoryID 时，重启核对回落到计划级 targetCategoryID")
    func reconcileLegacyPlanWithoutItemCategoryIDFallsBackToPlanCategory() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("old.pdf", contents: "legacy")
        let version = try FileInspection.version(at: directory.url("old.pdf"))

        try FileManager.default.createDirectory(at: directory.url(FileKind.documents.directoryName), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory.url("old.pdf"), to: directory.url("\(FileKind.documents.directoryName)/old.pdf"))

        let grant = makeGrant(for: directory)
        let template = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.documents.categoryID,
            items: [
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "old.pdf",
                    targetRelativePath: "\(FileKind.documents.directoryName)/old.pdf",
                    categoryID: FileKind.documents.categoryID,
                    expectedVersion: version,
                    status: .executing
                )
            ],
            status: .running,
            createdAt: Date(),
            confirmedAt: Date()
        )
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as? [String: Any])
        var rawItems = try #require(json["items"] as? [[String: Any]])
        rawItems[0].removeValue(forKey: "categoryID")
        json["items"] = rawItems
        let decoded = try JSONDecoder().decode(OperationPlan.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.items.first?.categoryID == nil)

        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        try await repository.savePlan(decoded)

        let report = await ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
            .reconcilePendingWork()
        #expect(report.completedRecords == 1)
        let record = try #require(await repository.snapshot().records.first)
        #expect(record.categoryID == FileKind.documents.categoryID)
    }

    @MainActor
    @Test("记账和收尾写计划都失败时：待核对列表显示 executing 条目，重新核对后补记废纸篓记录与书签")
    func loggingAndFinalPlanFailureStayVisibleAndRecoverTrashRecord() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("oops.pdf", contents: "trash-me")
        let trashRoot = directory.root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        let baseRepo = InMemoryRepository()
        let flakyRepo = FlakyLoggingRepository(base: baseRepo)
        let grant = makeGrant(for: directory)
        try await baseRepo.upsertGrant(grant)

        var settings = AppSettings.default
        settings.isPaused = true
        let model = AppModel(
            repository: flakyRepo,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false,
            mutator: IsolatedTrashMutator(trashDirectory: trashRoot)
        )
        await model.bootstrap()

        let version = try FileInspection.version(at: directory.url(name))
        let plan = OperationPlan(
            grantID: grant.id,
            action: .trash,
            targetCategoryID: nil,
            items: [OperationItem(fileID: UUID(), sourceRelativePath: name, targetRelativePath: nil, expectedVersion: version)],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )

        // 允许 executing 落盘成功，然后同时让记账和收尾 updatePlan 失败（模拟磁盘写满）。
        flakyRepo.failAppendRecordAndUpdatePlan = true
        flakyRepo.failUpdatePlanAfterAppendFailure = true
        let outcome = await model.execute(plan)

        #expect(outcome?.abortedByLoggingFailure == true)
        #expect(model.banner?.level == .error)
        #expect(model.pendingOperationEntries.count == 1)
        #expect(model.canReconcileCurrentDirectory)
        let storedBefore = try #require(await baseRepo.snapshot().plans.first?.items.first)
        #expect(storedBefore.status == .executing)
        #expect(storedBefore.trashBookmark == nil)

        // 释放磁盘空间后点「重新核对当前目录」：先落盘内存中的最终计划，再补记废纸篓记录与书签。
        flakyRepo.failAppendRecordAndUpdatePlan = false
        flakyRepo.failUpdatePlanAfterAppendFailure = false
        await model.retryCurrentDirectoryReconciliation()

        #expect(model.pendingOperationEntries.isEmpty)
        let rebuilt = try #require(model.records.first)
        #expect(rebuilt.status == .succeeded)
        #expect(rebuilt.action == .trash)
        #expect(rebuilt.resultingTrashPath != nil)
        #expect(rebuilt.trashBookmark != nil)
    }

    @MainActor
    @Test("清除操作记录会丢弃未落盘的最终计划，之后执行新计划不会把旧计划写回")
    func clearOperationHistoryDiscardsUnsavedFinalPlans() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let first = try directory.writeFile("first.pdf", contents: "one")
        let second = try directory.writeFile("second.pdf", contents: "two")

        let baseRepo = InMemoryRepository()
        let flakyRepo = FlakyLoggingRepository(base: baseRepo)
        let grant = makeGrant(for: directory)
        try await baseRepo.upsertGrant(grant)

        var settings = AppSettings.default
        settings.isPaused = true
        let model = AppModel(
            repository: flakyRepo,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()

        let planA = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.documents.categoryID,
            items: [OperationItem(
                fileID: UUID(),
                sourceRelativePath: first,
                targetRelativePath: "\(FileKind.documents.directoryName)/\(first)",
                expectedVersion: try FileInspection.version(at: directory.url(first))
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        flakyRepo.failAppendRecordAndUpdatePlan = true
        flakyRepo.failUpdatePlanAfterAppendFailure = true
        let outcomeA = await model.execute(planA)
        #expect(outcomeA?.abortedByLoggingFailure == true)

        flakyRepo.failAppendRecordAndUpdatePlan = false
        flakyRepo.failUpdatePlanAfterAppendFailure = false
        await model.clearOperationHistory()
        #expect(await baseRepo.snapshot().plans.isEmpty)

        let planB = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.documents.categoryID,
            items: [OperationItem(
                fileID: UUID(),
                sourceRelativePath: second,
                targetRelativePath: "\(FileKind.documents.directoryName)/\(second)",
                expectedVersion: try FileInspection.version(at: directory.url(second))
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        _ = await model.execute(planB)

        let planIDs = await baseRepo.snapshot().plans.map(\.id)
        #expect(planIDs == [planB.id])
    }
}

/// 将「移到废纸篓」限制在测试临时目录下的 `.Trash` 子目录中，不碰真实 `~/.Trash`。
private struct IsolatedTrashMutator: FileSystemMutating {
    let trashDirectory: URL
    private let base = POSIXFileSystemMutator()

    func moveWithoutOverwrite(from: URL, to: URL) throws {
        try base.moveWithoutOverwrite(from: from, to: to)
    }

    func moveToTrash(_ url: URL) throws -> URL {
        let dest = trashDirectory.appendingPathComponent(url.lastPathComponent)
        try base.moveWithoutOverwrite(from: url, to: dest)
        return dest
    }

    func createDirectory(at url: URL) throws {
        try base.createDirectory(at: url)
    }
}

/// 可模拟「记账与收尾 updatePlan 同时失败」的仓储包装。
private final class FlakyLoggingRepository: Repository, @unchecked Sendable {
    private let base: InMemoryRepository
    private let lock = NSLock()
    private var _failAppendRecordAndUpdatePlan = false
    private var _failUpdatePlanAfterAppendFailure = false
    private var appendDidFail = false

    init(base: InMemoryRepository) { self.base = base }

    var failAppendRecordAndUpdatePlan: Bool {
        get { lock.withLock { _failAppendRecordAndUpdatePlan } }
        set { lock.withLock { _failAppendRecordAndUpdatePlan = newValue; if !newValue { appendDidFail = false } } }
    }

    var failUpdatePlanAfterAppendFailure: Bool {
        get { lock.withLock { _failUpdatePlanAfterAppendFailure } }
        set { lock.withLock { _failUpdatePlanAfterAppendFailure = newValue } }
    }

    func snapshot() async -> RepositorySnapshot { await base.snapshot() }
    func upsertGrant(_ grant: DirectoryGrant) async throws { try await base.upsertGrant(grant) }
    func removeGrant(id: UUID) async throws { try await base.removeGrant(id: id) }
    func applyScanResult(grantID: UUID, discovered: [FileRecord], vanishedFileIDs: [UUID]) async throws {
        try await base.applyScanResult(grantID: grantID, discovered: discovered, vanishedFileIDs: vanishedFileIDs)
    }
    func saveSuggestions(_ suggestions: [Suggestion]) async throws { try await base.saveSuggestions(suggestions) }
    func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws {
        try await base.updateSuggestionStatus(ids: ids, status: status)
    }
    func saveEnhancedSuggestion(_ suggestion: Suggestion, expectedBaseSuggestionID: UUID, expectedFileVersion: FileVersion) async throws -> Bool {
        try await base.saveEnhancedSuggestion(suggestion, expectedBaseSuggestionID: expectedBaseSuggestionID, expectedFileVersion: expectedFileVersion)
    }
    func saveDecision(_ decision: UserDecision) async throws { try await base.saveDecision(decision) }
    func saveDecisions(_ decisions: [UserDecision]) async throws { try await base.saveDecisions(decisions) }
    func removeDecisions(forFileID fileID: UUID) async throws { try await base.removeDecisions(forFileID: fileID) }
    func removeDecision(id: UUID) async throws { try await base.removeDecision(id: id) }
    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeIgnoreDecisions(fileID: fileID, identity: identity)
    }
    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeDecisions(kind: kind, fileID: fileID, identity: identity)
    }
    func savePlan(_ plan: OperationPlan) async throws { try await base.savePlan(plan) }
    func updatePlan(_ plan: OperationPlan) async throws {
        let shouldFail = lock.withLock { _failUpdatePlanAfterAppendFailure && appendDidFail }
        if shouldFail { throw PersistenceError.writeFailed }
        try await base.updatePlan(plan)
    }
    func appendRecord(_ record: OperationRecord) async throws { try await base.appendRecord(record) }
    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
        let shouldFail = lock.withLock {
            guard _failAppendRecordAndUpdatePlan else { return false }
            appendDidFail = true
            return true
        }
        if shouldFail { throw PersistenceError.writeFailed }
        try await base.appendRecordAndUpdatePlan(record, plan: plan)
    }
    func updateRecord(_ record: OperationRecord) async throws { try await base.updateRecord(record) }
    func savePreferenceRule(_ rule: PreferenceRule) async throws { try await base.savePreferenceRule(rule) }
    func deletePreferenceRule(id: UUID) async throws { try await base.deletePreferenceRule(id: id) }
    func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool {
        try await base.remapDeviceID(grantID: grantID, from: oldDeviceID, to: newDeviceID)
    }
    func clearOperationHistory() async throws { try await base.clearOperationHistory() }
    func clearSuggestionCache() async throws { try await base.clearSuggestionCache() }
    func resetAll() async throws { try await base.resetAll() }
}
