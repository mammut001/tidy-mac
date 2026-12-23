import Foundation
import Darwin
import Testing
@testable import TidyMac

@Suite("执行与恢复验收矩阵")
struct OperationExecutorTests {

    // MARK: 辅助

    private func makePlan(
        directory: TestDirectory,
        items: [OperationItem],
        action: OperationAction = .archive,
        categoryID: String? = ArchiveCategories.receipts.id,
        confirmed: Bool = true
    ) -> OperationPlan {
        OperationPlan(
            grantID: directory.grantID,
            action: action,
            targetCategoryID: categoryID,
            items: items,
            status: confirmed ? .confirmed : .draft,
            createdAt: Date(),
            confirmedAt: confirmed ? Date() : nil
        )
    }

    private func makeItem(
        for relative: String,
        in directory: TestDirectory,
        target: String? = "已归档/票据/\(UUID().uuidString)"
    ) throws -> OperationItem {
        let version = try FileInspection.version(at: directory.url(relative))
        return OperationItem(
            fileID: UUID(),
            sourceRelativePath: relative,
            targetRelativePath: target,
            expectedVersion: version
        )
    }

    // MARK: A01

    @Test("A01 未确认的计划不改变任何文件")
    func draftPlanDoesNotTouchFiles() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("invoice.pdf")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            access: TemporaryDirectoryAccess()
        )
        let plan = makePlan(directory: directory, items: [try makeItem(for: name, in: directory)], confirmed: false)

        _ = try await executor.execute(plan: plan, grant: makeGrant(for: directory))

        #expect(directory.exists(name))
        #expect(!directory.exists("已归档"))
        #expect(await repository.snapshot().records.isEmpty)
    }

    // MARK: A02

    @Test("A02 目标已有同名文件时不覆盖，当前项跳过")
    func existingTargetIsNotOverwritten() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("assets.zip", contents: "new-content")

        // 预先在目标位置放一份同名但内容不同的文件。
        let targetDir = directory.url("已归档/票据")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try "existing-content".data(using: .utf8)?.write(to: targetDir.appendingPathComponent(name))

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            access: TemporaryDirectoryAccess()
        )
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "已归档/票据/\(name)",
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )
        let plan = makePlan(directory: directory, items: [item])

        let outcome = try await executor.execute(plan: plan, grant: makeGrant(for: directory))

        // 两份内容都还在：源未被移走，目标保持原内容。
        #expect(directory.exists(name))
        #expect(directory.contents(of: "已归档/票据/\(name)") == "existing-content")
        #expect(directory.contents(of: name) == "new-content")
        #expect(outcome.plan.items[0].status == .skipped)
        #expect(outcome.plan.items[0].issue == .targetExists)
    }

    // MARK: A03

    @Test("A03 预览后文件被修改，旧计划失效并跳过")
    func changedFileIsSkipped() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("notes.pdf", contents: "original")
        let item = try makeItem(for: name, in: directory, target: nil)

        // 在确认与执行之间修改文件。
        try "changed-and-longer".data(using: .utf8)?.write(to: directory.url(name))

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            access: TemporaryDirectoryAccess()
        )
        let plan = makePlan(directory: directory, items: [item])

        let outcome = try await executor.execute(plan: plan, grant: makeGrant(for: directory))

        #expect(directory.exists(name))
        #expect(outcome.plan.items[0].status == .skipped)
        #expect(outcome.plan.items[0].issue == .sourceChanged)
    }

    @Test("A03 同名新文件不继承旧身份，计划失效")
    func replacedFileKeepsOwnIdentity() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("report.pdf", contents: "first")
        let item = try makeItem(for: name, in: directory)

        // 删除后重建，inode 变化，即便内容长度相同也不能沿用旧决策。
        try FileManager.default.removeItem(at: directory.url(name))
        try directory.writeFile(name, contents: "other")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(outcome.plan.items[0].status == .skipped)
    }

    @Test("A03b 执行期间文件被改动（整理的同时在 Finder 里保存）：该项跳过并记账，其余照常完成")
    func changedDuringExecutionIsSkippedAndRecorded() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let first = try directory.writeFile("first.pdf", contents: "first")
        let second = try directory.writeFile("second.pdf", contents: "second")
        let items = [try makeItem(for: first, in: directory), try makeItem(for: second, in: directory)]

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let secondURL = directory.url(second)

        // 第一项完成的那一刻改第二项：模拟整理进行中，Finder 里保存了这个文件。
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: items),
            grant: makeGrant(for: directory),
            onItemUpdate: { item in
                guard item.sourceRelativePath == first, item.status == .succeeded else { return }
                try? "edited-in-finder-and-longer".data(using: .utf8)?.write(to: secondURL)
            }
        )

        #expect(outcome.plan.items[0].status == .succeeded)
        #expect(outcome.plan.items[1].status == .skipped)
        #expect(outcome.plan.items[1].issue == .sourceChanged)
        // 没被搬走，内容也没丢。
        #expect(directory.exists(second))
        #expect(directory.contents(of: second) == "edited-in-finder-and-longer")
        // 跳过也要记账：记录里能看到这一条。
        let records = await repository.snapshot().records
        #expect(records.contains { $0.originalRelativePath == second && $0.status == .skipped })
    }

    // MARK: A04

    @Test("A04 路径穿越输入被拒绝，授权根外无变更")
    func pathTraversalIsRejected() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        let outside = try TestDirectory(name: "outside-\(UUID().uuidString)")
        defer { outside.cleanup() }
        try outside.writeFile("secret.txt")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "../\(outside.root.lastPathComponent)/secret.txt",
            targetRelativePath: "已归档/票据/secret.txt",
            expectedVersion: try FileInspection.version(at: outside.url("secret.txt"))
        )

        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(outside.exists("secret.txt"))
        #expect(!directory.exists("已归档"))
        #expect(outcome.plan.items[0].status == .skipped)
    }

    @Test("A04 符号链接不被跟随")
    func symbolicLinkIsNotFollowed() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let outside = try TestDirectory(name: "target-\(UUID().uuidString)")
        defer { outside.cleanup() }
        try outside.writeFile("linked.txt")

        let linkURL = directory.url("link.txt")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside.url("linked.txt"))

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        // 用链接本身的身份构造计划，执行时应因不是普通文件而跳过。
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "link.txt",
            targetRelativePath: "已归档/票据/link.txt",
            expectedVersion: try FileInspection.version(at: linkURL)
        )

        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(outside.exists("linked.txt"))
        #expect(directory.exists("link.txt"))
        #expect(outcome.plan.items[0].status == .skipped)
    }

    @Test("A04 归档目录被替换成符号链接时拒绝写入")
    func symlinkedTargetDirectoryIsRejected() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("paper.pdf")

        let outside = try TestDirectory(name: "escape-\(UUID().uuidString)")
        defer { outside.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("已归档"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: directory.url("已归档/票据"),
            withDestinationURL: outside.root
        )

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let item = try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(outcome.plan.items[0].status == .skipped)
        #expect(!outside.exists(name))
        #expect(directory.exists(name))
    }

    // MARK: A06

    @Test("A06 授权不可用时全部跳过，不触碰文件")
    func unavailableGrantSkipsEverything() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("doc.pdf")
        let item = try makeItem(for: name, in: directory)

        struct FailingAccess: DirectoryAccessing {
            func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
                throw DirectoryAccessError.bookmarkStale
            }
        }

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: FailingAccess())
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(directory.exists(name))
        #expect(outcome.plan.items[0].status == .skipped)
        #expect(outcome.plan.items[0].issue == .grantUnavailable)
    }

    // MARK: A07

    @Test("A07 一批中一项失败，其他项结果仍准确")
    func partialFailureReportsPerItem() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let firstName = try directory.writeFile("a.pdf")
        let secondName = try directory.writeFile("b.pdf")
        let thirdName = try directory.writeFile("c.pdf")

        let mutator = FlakyMutator()
        mutator.failAtCall = 2

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            mutator: mutator,
            access: TemporaryDirectoryAccess()
        )

        let items = [
            try makeItem(for: firstName, in: directory, target: "已归档/票据/\(firstName)"),
            try makeItem(for: secondName, in: directory, target: "已归档/票据/\(secondName)"),
            try makeItem(for: thirdName, in: directory, target: "已归档/票据/\(thirdName)"),
        ]

        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: items),
            grant: makeGrant(for: directory)
        )

        #expect(outcome.plan.items[0].status == .succeeded)
        #expect(outcome.plan.items[1].status == .failed)
        #expect(outcome.plan.items[2].status == .succeeded)
        #expect(outcome.plan.failedCount == 1)
        #expect(outcome.plan.succeededCount == 2)
        #expect(outcome.plan.status == .completedWithIssues)

        // 已成功项必须真的落地，失败项留在原位。
        #expect(directory.exists("已归档/票据/\(firstName)"))
        #expect(directory.exists(secondName))
        #expect(directory.exists("已归档/票据/\(thirdName)"))
    }

    // MARK: 停止

    @Test("A07 执行中停止只阻止后续项，已成功项保留")
    func stopOnlyBlocksRemainingItems() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let firstName = try directory.writeFile("1.pdf")
        let secondName = try directory.writeFile("2.pdf")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            access: TemporaryDirectoryAccess()
        )

        let items = [
            try makeItem(for: firstName, in: directory, target: "已归档/票据/\(firstName)"),
            try makeItem(for: secondName, in: directory, target: "已归档/票据/\(secondName)"),
        ]

        let firstID = items[0].id
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: items),
            grant: makeGrant(for: directory)
        ) { item in
            if item.id == firstID, item.status == .executing { executor.stopFlag.set() }
        }

        #expect(outcome.stoppedByUser)
        #expect(outcome.plan.items[0].status == .succeeded)
        #expect(outcome.plan.items[1].status == .skipped)
        #expect(outcome.plan.items[1].issue == .userStopped)
        #expect(directory.exists("已归档/票据/\(firstName)"))
        #expect(directory.exists(secondName))
    }

    @Test("自动整理在批次交接时收到停止，下一批不会移动文件")
    func stoppedChainCannotStartMovingInNextPlan() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("waiting.pdf")
        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let grant = makeGrant(for: directory)
        let item = try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")
        let chainStop = StopFlag()
        chainStop.set()

        let stopped = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]), grant: grant, chainStop: chainStop
        )
        #expect(stopped.stoppedByUser)
        #expect(stopped.plan.items.first?.issue == .userStopped)
        #expect(directory.exists(name))
        #expect(await repository.snapshot().records.isEmpty)

        let manual = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]), grant: grant
        )
        #expect(manual.plan.succeededCount == 1)
        #expect(!directory.exists(name))
    }

    // MARK: A08

    /// 执行器的写入顺序：savePlan(running)、第 1 项 updatePlan(executing)、移动、
    /// appendRecordAndUpdatePlan（记录与计划在同一次写入里）、第 2 项 updatePlan(executing)……
    /// 用"再放行 N 次写入"精确选中要失败的那一次，不依赖时间。
    private func makeTwoFileRun(
        _ directory: TestDirectory
    ) throws -> (plan: OperationPlan, first: String, second: String) {
        let first = try directory.writeFile("x.pdf")
        let second = try directory.writeFile("y.pdf")
        let items = [
            try makeItem(for: first, in: directory, target: "已归档/票据/\(first)"),
            try makeItem(for: second, in: directory, target: "已归档/票据/\(second)"),
        ]
        return (makePlan(directory: directory, items: items), first, second)
    }

    @Test("A08a 执行中状态写入失败：该项不移动，后续项不动，两项都标为跳过")
    func executingStateWriteFailureLeavesFileUnmoved() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let run = try makeTwoFileRun(directory)
        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        // 放行 savePlan(running)；第 1 项的 updatePlan(executing) 失败。
        repository.failWrites(after: 1)
        let outcome = try await executor.execute(plan: run.plan, grant: makeGrant(for: directory))

        let snapshot = await repository.snapshot()
        #expect(outcome.abortedByLoggingFailure)
        #expect(outcome.plan.items.map(\.status) == [.skipped, .skipped])
        #expect(outcome.plan.items.allSatisfy { $0.issue == nil && $0.finishedAt != nil })
        #expect(directory.exists(run.first))
        #expect(directory.exists(run.second))
        #expect(!directory.exists("已归档/票据/\(run.first)"))
        #expect(!directory.exists("已归档/票据/\(run.second)"))
        #expect(snapshot.records.isEmpty)
    }

    @Test("A08b 移动成功后记录写入失败：该项待核对、后续项不动，重启核对补记一条记录")
    func recordWriteFailureAfterMoveStopsAndReconciles() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let run = try makeTwoFileRun(directory)
        let repository = InMemoryRepository()
        try await repository.upsertGrant(makeGrant(for: directory))
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        // 放行 savePlan 和第 1 项的 updatePlan(executing)；appendRecord 失败。
        repository.failWrites(after: 2)
        let outcome = try await executor.execute(plan: run.plan, grant: makeGrant(for: directory))

        var snapshot = await repository.snapshot()
        #expect(outcome.abortedByLoggingFailure)
        #expect(outcome.plan.items.map(\.status) == [.needsReconciliation, .skipped])
        #expect(directory.exists("已归档/票据/\(run.first)"))
        #expect(!directory.exists(run.first))
        #expect(directory.exists(run.second))
        #expect(!directory.exists("已归档/票据/\(run.second)"))
        #expect(snapshot.records.isEmpty)

        repository.stopFailingWrites()
        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        let report = await service.reconcilePendingWork()
        snapshot = await repository.snapshot()
        #expect(!report.writeFailed)
        #expect(snapshot.records.count == 1)
        #expect(snapshot.records.first?.itemID == run.plan.items[0].id)
        #expect(snapshot.records.first?.status == .succeeded)
        #expect(snapshot.plans.first?.items.map(\.status) == [.succeeded, .skipped])
        #expect(directory.exists(run.second))
    }

    @Test("写入失败后重试落盘再核对：从未开始的条目不会被误标待核对")
    func flushAfterWriteFailureDoesNotMarkNeverStartedItemAsNeedsCheck() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let run = try makeTwoFileRun(directory)
        let grant = makeGrant(for: directory)
        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        // 放行 savePlan(running) 和第 1 项的 updatePlan(executing)；记账和收尾写入都失败。
        repository.failWrites(after: 2)
        let outcome = try await executor.execute(plan: run.plan, grant: grant)
        #expect(outcome.abortedByLoggingFailure)

        // 模拟在恢复写入之前，第 2 项（从未开始）的目标位置已经出现另一个同名文件。
        try directory.writeFile("已归档/票据/\(run.second)", contents: "other")

        repository.stopFailingWrites()
        let flushed = await executor.flushUnsavedFinalPlans(grantID: grant.id)
        #expect(flushed)

        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        let report = await service.reconcilePendingWork(grantID: grant.id)
        let snapshot = await repository.snapshot()

        #expect(!report.writeFailed)
        #expect(report.inspectedItems == 1)
        #expect(report.completedRecords == 1)
        #expect(report.needsAttention == 0)
        #expect(snapshot.records.count == 1)
        #expect(snapshot.records.first?.itemID == run.plan.items[0].id)
        #expect(snapshot.plans.first?.items.map(\.status) == [.succeeded, .skipped])
        #expect(directory.exists(run.second))
        #expect(directory.contents(of: "已归档/票据/\(run.second)") == "other")
    }

    @Test("A08c 记录与计划在同一次写入里：不会出现「记录已写、计划还显示执行中」的半截状态")
    func recordAndPlanArePersistedTogether() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let run = try makeTwoFileRun(directory)
        let repository = InMemoryRepository()
        try await repository.upsertGrant(makeGrant(for: directory))
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        // 放行 savePlan、第 1 项的 updatePlan(executing)、记录与计划的合并写入；
        // 第 2 项的 updatePlan(executing) 失败。
        repository.failWrites(after: 3)
        let outcome = try await executor.execute(plan: run.plan, grant: makeGrant(for: directory))

        var snapshot = await repository.snapshot()
        #expect(outcome.abortedByLoggingFailure)
        #expect(directory.exists("已归档/票据/\(run.first)"))
        #expect(directory.exists(run.second))
        #expect(snapshot.records.count == 1)
        // 记录既然落盘了，计划里这一项就必须同时是「已完成」：
        // 以前记录和计划分两次写，这里会看到记录已写、计划还停在执行中。
        #expect(snapshot.plans.first?.items.first?.status == .succeeded)

        repository.stopFailingWrites()
        let service = ReconciliationService(repository: repository, access: TemporaryDirectoryAccess())
        let report = await service.reconcilePendingWork()
        snapshot = await repository.snapshot()
        #expect(!report.writeFailed)
        #expect(snapshot.records.count == 1)
        #expect(snapshot.records.first?.itemID == run.plan.items[0].id)
        #expect(snapshot.plans.first?.items.map(\.status) == [.succeeded, .skipped])
        #expect(snapshot.plans.first?.status == .completedWithIssues)
        #expect(directory.exists(run.second))
    }

    @Test("A08d 每移动一个文件只写两次状态：执行中一次、记录与计划一起一次")
    func eachFileCostsTwoStateWrites() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let run = try makeTwoFileRun(directory)
        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        let before = repository.writeCount
        let outcome = try await executor.execute(plan: run.plan, grant: makeGrant(for: directory))
        let writes = repository.writeCount - before

        #expect(outcome.plan.succeededCount == 2)
        // savePlan(running) + 2 项 ×（executing + 记录与计划）+ 收尾计划 = 6 次。
        // 以前记录和计划分开写：每项三次，一千个文件的批次就是三千次整文件重写。
        #expect(writes == 6, "两个文件的批次写了 \(writes) 次状态")
    }

    @Test("停止后最终状态写入失败，已完成项保有记录并报告写入失败")
    func finalPlanWriteFailureAfterStop() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let first = try directory.writeFile("first.pdf")
        let second = try directory.writeFile("second.pdf")
        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let items = [
            try makeItem(for: first, in: directory, target: "已归档/票据/\(first)"),
            try makeItem(for: second, in: directory, target: "已归档/票据/\(second)")
        ]
        let firstID = items[0].id
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: items), grant: makeGrant(for: directory)
        ) { item in
            if item.id == firstID, item.status == .executing { executor.stopFlag.set() }
            if item.issue == .userStopped { repository.failWrites = true }
        }

        let snapshot = await repository.snapshot()
        #expect(outcome.stoppedByUser)
        #expect(outcome.abortedByLoggingFailure)
        #expect(snapshot.records.map(\.originalRelativePath) == [first])
        #expect(snapshot.plans.first?.status == .running)
        #expect(directory.exists("已归档/票据/\(first)"))
        #expect(directory.exists(second))
    }

    // MARK: 重复点击

    @Test("M3 同一计划重复提交不会重复处理")
    func samePlanExecutesOnce() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("once.pdf")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let plan = makePlan(
            directory: directory,
            items: [try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")]
        )

        _ = try await executor.execute(plan: plan, grant: makeGrant(for: directory))
        let second = try await executor.execute(plan: plan, grant: makeGrant(for: directory))

        #expect(second.plan.succeededCount == 0)
        let records = await repository.snapshot().records
        #expect(records.count == 1)
        #expect(directory.exists("已归档/票据/\(name)"))
    }

    @Test("不同授权的计划不能执行，即使路径和文件身份相同")
    func rejectsPlanUnderAnotherGrant() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("invoice.pdf", contents: "same file")
        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let plan = makePlan(
            directory: directory,
            items: [try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")]
        )
        let otherGrant = DirectoryGrant(bookmark: Data(), displayPath: directory.root.path, createdAt: Date())

        await #expect(throws: ExecutorError.planGrantMismatch) {
            try await executor.execute(plan: plan, grant: otherGrant)
        }
        let rejected = await repository.snapshot()
        #expect(rejected.plans.isEmpty)
        #expect(rejected.records.isEmpty)
        #expect(directory.contents(of: name) == "same file")

        let valid = try await executor.execute(plan: plan, grant: makeGrant(for: directory))
        #expect(valid.plan.succeededCount == 1)
    }

    // MARK: 废纸篓

    @Test("M3 移到废纸篓记录返回位置，且源文件离开原位")
    func trashRecordsResultingPath() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("junk.tmp")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: nil,
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )

        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item], action: .trash, categoryID: nil),
            grant: makeGrant(for: directory)
        )

        #expect(!directory.exists(name))
        #expect(outcome.plan.items[0].status == .succeeded)
        let record = await repository.snapshot().records.first
        #expect(record?.resultingTrashPath != nil)
        // 清理：把移到废纸篓的测试文件删掉，避免堆在真实废纸篓。
        if let path = record?.resultingTrashPath {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// 移到废纸篓总是被系统拒绝（例如文件被锁定、所在卷没有废纸篓），文件不动。
    private struct TrashRejectingMutator: FileSystemMutating {
        let base = POSIXFileSystemMutator()
        func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
        func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
        func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    }

    @Test("C7 移到废纸篓被拒绝、文件仍在原处时记为失败，不留下永远待核对的条目")
    func rejectedTrashWithFileInPlaceIsAFailure() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("locked.txt", contents: "keep")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(
            repository: repository,
            mutator: TrashRejectingMutator(),
            access: TemporaryDirectoryAccess()
        )
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: nil,
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )

        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item], action: .trash, categoryID: nil),
            grant: makeGrant(for: directory)
        )

        #expect(directory.contents(of: name) == "keep")
        #expect(outcome.plan.items[0].status == .failed)
        #expect(outcome.plan.pendingReconciliationCount == 0)
        let record = await repository.snapshot().records.first
        #expect(record?.status == .failed)
    }

    // MARK: 归档目录创建

    @Test("M3 归档目录只在确认后创建，且类别目录正确")
    func archiveCreatesCategoryDirectory() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("invoice.pdf")

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let item = try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")

        _ = try await executor.execute(
            plan: makePlan(directory: directory, items: [item], categoryID: ArchiveCategories.receipts.id),
            grant: makeGrant(for: directory)
        )

        #expect(directory.exists("已归档/票据/\(name)"))
        #expect(!directory.exists(name))
    }

    // MARK: 审查发现 13（废纸篓恢复边界）

    @Test("F13 废纸篓书签解析到 .Trash 之外时，不提供恢复且执行器不移动文件")
    func trashRestoreRejectsBookmarkResolvedOutsideTrash() async throws {
        let root = try TestDirectory()
        defer { root.cleanup() }
        let outside = try TestDirectory()
        defer { outside.cleanup() }

        // 先在 .Trash 目录内创建文件并生成书签，模拟真实移入废纸篓。
        let trashDir = outside.url(".Trash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let trashURL = trashDir.appendingPathComponent("invoice.pdf")
        try "tax-return".data(using: .utf8)?.write(to: trashURL)
        let originalVersion = try FileInspection.version(at: trashURL)
        let bookmark = try trashURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        // 模拟用户已经把文件从废纸篓拖到别的目录（同一 inode，书签会跟随到新位置）。
        let userPlacedDir = outside.url("Documents/Taxes")
        try FileManager.default.createDirectory(at: userPlacedDir, withIntermediateDirectories: true)
        let userPlacedURL = userPlacedDir.appendingPathComponent("invoice.pdf")
        try FileManager.default.moveItem(at: trashURL, to: userPlacedURL)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: root)
        try await repository.upsertGrant(grant)
        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .trash,
            originalRelativePath: "invoice.pdf",
            originalDisplayName: "invoice.pdf",
            resultingRelativePath: nil,
            resultingTrashPath: trashURL.path,
            trashBookmark: bookmark,
            versionBefore: originalVersion,
            versionAfter: originalVersion,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)

        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability == .unavailable(reason: "文件已不在废纸篓中"))

        // 即使直接向执行器提交恢复计划，也必须跳过，不能把用户放好的文件搬回授权目录。
        let restorePlan = OperationPlan(
            grantID: grant.id,
            action: .restoreFromTrash,
            targetCategoryID: nil,
            restoresRecordID: record.id,
            items: [OperationItem(
                fileID: record.fileID,
                sourceRelativePath: trashURL.path,
                targetRelativePath: "invoice.pdf",
                expectedVersion: originalVersion,
                trashBookmark: bookmark
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let outcome = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(outcome.plan.items.first?.status == .skipped)
        #expect(outcome.plan.items.first?.issue == .sourceMissing)
        #expect(!root.exists("invoice.pdf"))
        #expect(FileManager.default.fileExists(atPath: userPlacedURL.path))
    }

    @Test("F13 isInsideTrash 判断路径是否位于 .Trash 或 .Trashes 目录内")
    func isInsideTrashChecksPathComponents() {
        #expect(RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/.Trash/report.pdf")))
        #expect(RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/.Trash/subfolder/report.pdf")))
        #expect(RestoreService.isInsideTrash(URL(fileURLWithPath: "/Volumes/External/.Trashes/501/report.pdf")))
        #expect(FileIdentityCheck.isInsideTrash(URL(fileURLWithPath: "/private/tmp/test/.Trash/a.txt")))

        #expect(!RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/Downloads/report.pdf")))
        #expect(!RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/Documents/Taxes/invoice.pdf")))
        #expect(!RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/.Trash")))
        #expect(!RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/.Trash/../Documents/report.pdf")))
        #expect(!RestoreService.isInsideTrash(URL(fileURLWithPath: "/Users/alice/.TrashCan/report.pdf")))
    }

    @Test("手动归档文件夹：移入「文件夹/」保留内部文件、同名冲突跳过、拒绝符号链接和 autoSort、支持恢复与旧 JSON 兼容解码")
    func manualFolderArchiveRestoreAndSafety() async throws {
        let directory = try TestDirectory(name: "folder-ops-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(at: directory.url("SYS5170_peer_reviews"), withIntermediateDirectories: true)
        try directory.writeFile("SYS5170_peer_reviews/review.docx", contents: "peer-review-data")

        let repository = InMemoryRepository()
        let model = await MainActor.run {
            AppModel(
                repository: repository,
                access: TemporaryDirectoryAccess(),
                thresholds: .default,
                classifier: FakeClassifier(),
                extractor: FakeExtractor(),
                settingsStore: InMemorySettingsStore(),
                watcher: ManualDirectoryWatcher(),
                loginItems: FakeLoginItemManager(),
                notifications: FakeNotificationDeliverer(),
                automaticallyBootstrap: false
            )
        }
        await model.authorize(url: directory.root)
        await MainActor.run { model.startScan() }
        await model.waitUntilIdle(timeout: 10)

        let folder = try #require(await MainActor.run { model.topLevelFolders.first { $0.displayName == "SYS5170_peer_reviews" } })
        let plan = try await MainActor.run {
            try model.makeFolderPlan(action: .archive, folderIDs: [folder.id])
        }
        #expect(plan.origin == .manual)
        #expect(plan.items.first?.isDirectory == true)

        let outcome = await model.execute(plan)
        await model.waitUntilIdle(timeout: 10)
        #expect(outcome?.plan.succeededCount == 1)
        #expect(!directory.exists("SYS5170_peer_reviews"))
        #expect(directory.contents(of: "文件夹/SYS5170_peer_reviews/review.docx") == "peer-review-data")

        // 恢复回顶层，内容完整，且重复恢复被阻止
        let candidate = try #require(await MainActor.run {
            model.restoreCandidates.first { $0.displayName == "SYS5170_peer_reviews" }
        })
        #expect(candidate.availability == .available)
        await model.restore(candidate)
        await model.waitUntilIdle(timeout: 10)
        #expect(directory.contents(of: "SYS5170_peer_reviews/review.docx") == "peer-review-data")
        #expect(!directory.exists("文件夹/SYS5170_peer_reviews"))

        let afterRestore = try #require(await MainActor.run {
            model.restoreCandidates.first { $0.record.id == candidate.record.id }
        })
        #expect(afterRestore.availability == .unavailable(reason: "这份文件已经恢复过"))

        // 同名目标已存在时跳过不覆盖
        try FileManager.default.createDirectory(at: directory.url("文件夹/SYS5170_peer_reviews"), withIntermediateDirectories: true)
        try directory.writeFile("文件夹/SYS5170_peer_reviews/existing.txt", contents: "existing")
        let conflictFolder = try #require(await MainActor.run {
            model.topLevelFolders.first { $0.displayName == "SYS5170_peer_reviews" }
        })
        let conflictPlan = try await MainActor.run {
            try model.makeFolderPlan(action: .archive, folderIDs: [conflictFolder.id])
        }
        let conflictOutcome = await model.execute(conflictPlan)
        await model.waitUntilIdle(timeout: 10)
        #expect(conflictOutcome?.plan.items.first?.status == .skipped)
        #expect(conflictOutcome?.plan.items.first?.issue == .targetExists)
        #expect(directory.contents(of: "文件夹/SYS5170_peer_reviews/existing.txt") == "existing")
        #expect(directory.contents(of: "SYS5170_peer_reviews/review.docx") == "peer-review-data")

        // 自动整理来源的计划绝不允许移动文件夹
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let grant = makeGrant(for: directory)
        let folderVersion = try FileInspection.version(at: directory.url("SYS5170_peer_reviews"))
        let autoSortDirPlan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FolderArchive.categoryID,
            items: [OperationItem(
                fileID: UUID(),
                sourceRelativePath: "SYS5170_peer_reviews",
                targetRelativePath: "文件夹/SYS5170_peer_reviews",
                expectedVersion: folderVersion,
                isDirectory: true
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date(),
            origin: .autoSort,
            collisionPolicy: .appendSuffix
        )
        let autoOutcome = try await executor.execute(plan: autoSortDirPlan, grant: grant)
        #expect(autoOutcome.plan.items.first?.status == .skipped)
        #expect(autoOutcome.plan.items.first?.issue == .notRegularFile)

        // 旧 JSON 不含 isDirectory 字段时默认解码为 false
        let legacyVersion = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: 2),
            size: 10,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            statusChangedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encodedItem = try JSONEncoder().encode(OperationItem(
            fileID: UUID(),
            sourceRelativePath: "a.txt",
            targetRelativePath: "文档/a.txt",
            expectedVersion: legacyVersion
        ))
        var itemDict = try #require(try JSONSerialization.jsonObject(with: encodedItem) as? [String: Any])
        itemDict.removeValue(forKey: "isDirectory")
        let legacyItemData = try JSONSerialization.data(withJSONObject: itemDict)
        let decodedItem = try JSONDecoder().decode(OperationItem.self, from: legacyItemData)
        #expect(decodedItem.isDirectory == false)
    }

    // MARK: 锁定、卷不支持、文件名原样

    /// 改名一律被拒绝，用来确认「锁定的文件不会退回任何会覆盖的改名方式」。
    private struct RejectingMutator: FileSystemMutating {
        let code: Int32
        let base = POSIXFileSystemMutator()
        func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(code) }
        func moveWithoutOverwrite(from: URL, toParent parent: URL, leafName: String) throws {
            throw FileSystemMutationError.operationRejected(code)
        }
        func moveToTrash(_ url: URL) throws -> URL { try base.moveToTrash(url) }
        func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    }

    @Test("锁定的文件（Finder「已锁定」）不改名：明确说「已锁定」，不是「未知错误」")
    func lockedFileIsReportedAsLocked() async throws {
        let directory = try TestDirectory(name: "locked-\(UUID().uuidString)")
        defer {
            // 解锁再清理：锁定的文件删不掉。
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.url("locked.pdf").path)
            directory.cleanup()
        }
        let name = try directory.writeFile("locked.pdf", contents: "keep")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.url(name).path)
        #expect(FileInspection.isLocked(at: directory.url(name)))

        let repository = InMemoryRepository()
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let item = try makeItem(for: name, in: directory, target: "已归档/票据/\(name)")
        let outcome = try await executor.execute(
            plan: makePlan(directory: directory, items: [item]),
            grant: makeGrant(for: directory)
        )

        #expect(directory.contents(of: name) == "keep")
        #expect(!directory.exists("已归档"))
        #expect(outcome.plan.items[0].status == .skipped)
        #expect(outcome.plan.items[0].issue == .fileLocked)
        let record = await repository.snapshot().records.first
        #expect(record?.issue == .fileLocked)
    }

    @Test("系统拒绝改名（EPERM）时说「已锁定」，ENOTSUP 时说「这个磁盘不支持安全的移动方式」")
    func rejectedRenameExplainsWhy() async throws {
        let directory = try TestDirectory(name: "eperm-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let name = try directory.writeFile("report.pdf")
        let grant = makeGrant(for: directory)

        for (code, expected) in [(EPERM, OperationIssue.fileLocked), (ENOTSUP, .volumeUnsupported)] {
            let repository = InMemoryRepository()
            let executor = OperationExecutor(
                repository: repository,
                mutator: RejectingMutator(code: code),
                access: TemporaryDirectoryAccess()
            )
            let outcome = try await executor.execute(
                plan: makePlan(directory: directory, items: [try makeItem(for: name, in: directory)]),
                grant: grant
            )
            #expect(outcome.plan.items[0].status == .failed, "errno \(code) 应记成失败")
            #expect(outcome.plan.items[0].issue == expected, "errno \(code) 的原因应说清楚")
            // 绝不退回会覆盖的改名方式：文件还在原处。
            #expect(directory.exists(name))
        }
    }

    @Test("恢复时系统拒绝改名（EPERM）也给出具体原因，不是「未知错误」")
    func restoreRejectionExplainsWhy() async throws {
        let directory = try TestDirectory(name: "restore-eperm-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/report.pdf")

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        let executor = OperationExecutor(
            repository: repository,
            mutator: RejectingMutator(code: EPERM),
            access: TemporaryDirectoryAccess()
        )
        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: "文档/report.pdf",
            targetRelativePath: "report.pdf",
            expectedVersion: try FileInspection.version(at: directory.url("文档/report.pdf"))
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .restore,
            targetCategoryID: nil,
            items: [item],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let outcome = try await executor.execute(plan: plan, grant: grant)

        #expect(outcome.plan.items[0].status == .failed)
        #expect(outcome.plan.items[0].issue == .fileLocked)
        #expect(directory.exists("文档/report.pdf"))
        #expect(!directory.exists("report.pdf"))
    }

    /// 磁盘上的原始字节（readdir 直接读，不经过 Foundation 的规范化）。
    private func rawNames(in directory: URL) throws -> [Data] {
        var result: [Data] = []
        let fd = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY)
        }
        guard fd >= 0 else { throw POSIXError(.EIO) }
        guard let dir = fdopendir(fd) else {
            close(fd)
            throw POSIXError(.EIO)
        }
        // closedir 会一并关掉 fd，这里不能再 close 一次。
        defer { closedir(dir) }
        while let entry = readdir(dir) {
            var name = entry.pointee.d_name
            let bytes = withUnsafeBytes(of: &name) { Data($0.prefix { $0 != 0 }) }
            if bytes == Data([0x2e]) || bytes == Data([0x2e, 0x2e]) { continue }   // . 与 ..
            result.append(bytes)
        }
        return result.sorted { $0.lexicographicallyPrecedes($1) }
    }

    @Test("归档与恢复都保留文件名在磁盘上的原始写法（NFC 不被改成 NFD）")
    func composedFileNameSurvivesArchiveAndRestore() async throws {
        let directory = try TestDirectory(name: "nfc-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 用 POSIX 调用按原样字节建文件：APFS 会照用户给的字节存，Foundation 则会把它分解。
        let name = "한\u{E9}.pdf"
        let path = directory.root.path + "/" + name
        var bytes = Array(path.utf8) + [0]
        let created = bytes.withUnsafeBufferPointer { buffer -> Int32 in
            let fd = creat(buffer.baseAddress!, 0o644)
            guard fd >= 0 else { return -1 }
            close(fd)
            return 0
        }
        #expect(created == 0)
        let expected = Data(name.utf8)
        #expect(try rawNames(in: directory.root) == [expected])

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        let item = OperationItem(
            fileID: UUID(),
            sourceRelativePath: name,
            targetRelativePath: "文档/\(name)",
            expectedVersion: try FileInspection.version(at: directory.url(name))
        )
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.documents.categoryID,
            items: [item],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let archived = try await executor.execute(plan: plan, grant: grant)
        #expect(archived.plan.succeededCount == 1)
        // 归档后：磁盘上的名字仍是原来的字节。
        #expect(try rawNames(in: directory.url("文档")) == [expected])

        let record = try #require(await repository.snapshot().records.first)
        let restorePlan = OperationPlan(
            grantID: grant.id,
            action: .restore,
            targetCategoryID: nil,
            restoresRecordID: record.id,
            items: [OperationItem(
                fileID: record.fileID,
                sourceRelativePath: try #require(record.resultingRelativePath),
                targetRelativePath: record.originalRelativePath,
                expectedVersion: try #require(record.versionAfter)
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let restored = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(restored.plan.succeededCount == 1)
        // 恢复后：仍是原来的字节，没有被分解。
        #expect(try rawNames(in: directory.root).filter { $0 != Data("文档".utf8) } == [expected])
    }

    @Test("原分类文件夹已删除时，纠正到安全箱的记录仍可恢复并重建父目录")
    func restoreRecreatesDeletedCategoryFolderForCorrectionRecord() async throws {
        let directory = try TestDirectory(name: "restore-missing-parent-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/secret-passwords.csv", contents: "url,username,password")
        let versionBefore = try FileInspection.version(at: directory.url("文档/secret-passwords.csv"))

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)

        // 模拟重评估把敏感文件从「文档」纠正到「安全箱」。
        let movePlan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.safeBox.categoryID,
            items: [OperationItem(
                fileID: UUID(),
                sourceRelativePath: "文档/secret-passwords.csv",
                targetRelativePath: "安全箱/secret-passwords.csv",
                expectedVersion: versionBefore
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let moved = try await executor.execute(plan: movePlan, grant: grant)
        #expect(moved.plan.succeededCount == 1)

        // 用户在 Finder 中删掉了已空的「文档」文件夹。
        try FileManager.default.removeItem(at: directory.url("文档"))
        #expect(!directory.exists("文档"))

        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability == .available)

        let restorePlan = try #require(try await service.makeRestorePlan(candidate: candidate, grant: grant))
        let restored = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(restored.plan.items.first?.status == .succeeded)
        #expect(directory.contents(of: "文档/secret-passwords.csv") == "url,username,password")
        #expect(!directory.exists("安全箱/secret-passwords.csv"))
    }

    @Test("原分类文件夹被换成符号链接时，恢复仍被拒绝且不写入外部目录")
    func restoreRefusesSymlinkedCategoryParent() async throws {
        let directory = try TestDirectory(name: "restore-symlink-parent-\(UUID().uuidString)")
        let outside = try TestDirectory(name: "restore-symlink-outside-\(UUID().uuidString)")
        defer {
            directory.cleanup()
            outside.cleanup()
        }

        try FileManager.default.createDirectory(at: directory.url("安全箱"), withIntermediateDirectories: true)
        try directory.writeFile("安全箱/secret-passwords.csv", contents: "keep-in-safebox")
        let version = try FileInspection.version(at: directory.url("安全箱/secret-passwords.csv"))
        try FileManager.default.createSymbolicLink(at: directory.url("文档"), withDestinationURL: outside.root)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .archive,
            originalRelativePath: "文档/secret-passwords.csv",
            originalDisplayName: "secret-passwords.csv",
            resultingRelativePath: "安全箱/secret-passwords.csv",
            resultingTrashPath: nil,
            versionBefore: version,
            versionAfter: version,
            categoryID: FileKind.safeBox.categoryID,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)

        let candidate = try #require(await service.restoreCandidates().first)
        #expect(candidate.availability == .unavailable(reason: "原位置不在授权范围内"))

        let restorePlan = OperationPlan(
            grantID: grant.id,
            action: .restore,
            targetCategoryID: nil,
            restoresRecordID: record.id,
            items: [OperationItem(
                fileID: record.fileID,
                sourceRelativePath: "安全箱/secret-passwords.csv",
                targetRelativePath: "文档/secret-passwords.csv",
                expectedVersion: version
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let outcome = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(outcome.plan.items.first?.status == .skipped)
        #expect(outcome.plan.items.first?.issue == .pathEscapesGrant)
        #expect(directory.contents(of: "安全箱/secret-passwords.csv") == "keep-in-safebox")
        #expect(!outside.exists("secret-passwords.csv"))
    }

    @Test("从废纸篓恢复时原分类文件夹已删除可重建恢复，符号链接父目录仍被拒绝")
    func trashRestoreRecreatesMissingParentAndRefusesSymlinkParent() async throws {
        let root = try TestDirectory(name: "trash-restore-parent-\(UUID().uuidString)")
        let outside = try TestDirectory(name: "trash-restore-outside-\(UUID().uuidString)")
        let fakeTrash = try TestDirectory(name: "trash-restore-bin-\(UUID().uuidString)")
        defer {
            root.cleanup()
            outside.cleanup()
            fakeTrash.cleanup()
        }

        let trashDir = fakeTrash.url(".Trash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let trashURL = trashDir.appendingPathComponent("note.txt")
        try "from-trash".data(using: .utf8)?.write(to: trashURL)
        let version = try FileInspection.version(at: trashURL)
        let bookmark = try trashURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        let repository = InMemoryRepository()
        let grant = makeGrant(for: root)
        try await repository.upsertGrant(grant)
        let record = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: grant.id,
            action: .trash,
            originalRelativePath: "文档/note.txt",
            originalDisplayName: "note.txt",
            resultingRelativePath: nil,
            resultingTrashPath: trashURL.path,
            trashBookmark: bookmark,
            versionBefore: version,
            versionAfter: version,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: Date()
        )
        try await repository.appendRecord(record)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let service = RestoreService(repository: repository, access: TemporaryDirectoryAccess(), executor: executor)

        // 先测父目录是符号链接：必须拒绝。
        try FileManager.default.createSymbolicLink(at: root.url("文档"), withDestinationURL: outside.root)
        let symlinkCandidate = try #require(await service.restoreCandidates().first)
        #expect(symlinkCandidate.availability == .unavailable(reason: "原位置不在授权范围内"))

        let symlinkPlan = OperationPlan(
            grantID: grant.id,
            action: .restoreFromTrash,
            targetCategoryID: nil,
            restoresRecordID: record.id,
            items: [OperationItem(
                fileID: record.fileID,
                sourceRelativePath: trashURL.path,
                targetRelativePath: "文档/note.txt",
                expectedVersion: version,
                trashBookmark: bookmark
            )],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        let symlinkOutcome = try await executor.execute(plan: symlinkPlan, grant: grant)
        #expect(symlinkOutcome.plan.items.first?.status == .skipped)
        #expect(symlinkOutcome.plan.items.first?.issue == .pathEscapesGrant)
        #expect(!outside.exists("note.txt"))
        #expect(FileManager.default.fileExists(atPath: trashURL.path))

        // 删除符号链接，模拟父目录不存在：应允许并重建父目录完成恢复。
        try FileManager.default.removeItem(at: root.url("文档"))
        let missingCandidate = try #require(await service.restoreCandidates().first)
        #expect(missingCandidate.availability == .available)

        let restorePlan = try #require(try await service.makeRestorePlan(candidate: missingCandidate, grant: grant))
        let outcome = try await executor.execute(plan: restorePlan, grant: grant)
        #expect(outcome.plan.items.first?.status == .succeeded)
        #expect(root.contents(of: "文档/note.txt") == "from-trash")
        #expect(!FileManager.default.fileExists(atPath: trashURL.path))
    }
}
