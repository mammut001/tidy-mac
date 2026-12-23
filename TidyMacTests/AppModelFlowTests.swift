import AppKit
import Foundation
import Testing
@testable import TidyMac

/// 通过 AppModel 验证界面所依赖的完整接线。
///
/// 这些测试跑的是 UI 实际调用的同一套方法（authorize → startScan → makePlan → execute），
/// 因此能覆盖"按钮接错了方法"这类问题。文件操作仍然只发生在临时目录。
@MainActor
@Suite("应用流程（AppModel 级别）")
struct AppModelFlowTests {

    @Test("M6 冷启动恢复目录后自动监视和扫描，不依赖 delegate 通知")
    func coldLaunchRestoresAuthorizedDirectory() async throws {
        let directory = try TestDirectory(name: "m6-relaunch-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("offline-new.txt", contents: "created while app was closed")
        var snapshot = RepositorySnapshot()
        snapshot.grants = [makeGrant(for: directory)]
        let watcher = ManualDirectoryWatcher()
        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(1)
        let model = AppModel(
            repository: InMemoryRepository(snapshot), access: TemporaryDirectoryAccess(),
            thresholds: thresholds, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: watcher,
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer()
        )
        let deadline = Date().addingTimeInterval(5)
        while (!model.isBootstrapped || model.reviewItems.isEmpty), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isBootstrapped)
        #expect(watcher.isRunning)
        #expect(model.reviewItems.map(\.file.displayName) == ["offline-new.txt"])
        #expect(model.reviewItems.allSatisfy { !$0.isSelected })
        #expect(model.records.isEmpty)
        model.stopMaintenanceForProbe()
    }

    @Test("M6 暂停时直接请求扫描也不会启动；恢复补扫暂停期间的新文件")
    func pauseGuardAndResumeCatchUp() async throws {
        let directory = try TestDirectory(name: "m6-catchup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("before.txt")
        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(1)
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(), thresholds: thresholds,
            classifier: FakeClassifier(), extractor: FakeExtractor(), settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(), loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(), automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        await model.setPaused(true)
        try directory.writeFile("during-pause.txt")
        model.startScan()
        #expect(!model.isScanning)
        #expect(model.reviewItems.count == 1)
        await model.setPaused(false)
        try await waitForScan(model)
        #expect(Set(model.reviewItems.map(\.file.displayName)) == ["before.txt", "during-pause.txt"])
        #expect(model.records.isEmpty)
        model.stopMaintenanceForProbe()
    }

    @Test("M6 无法建立持久仓储时不允许创建文件操作计划")
    func storageFallbackCannotModifyFiles() async throws {
        let directory = try TestDirectory(name: "m6-storage-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("keep.txt", contents: "must remain intact")
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            storageIssue: "无法保存整理记录", automaticallyBootstrap: false
        )
        await model.bootstrap()
        #expect(model.banner?.text == "无法保存整理记录")
        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .trash, selectedIDs: [UUID()])
        }
        #expect(directory.contents(of: "keep.txt") == "must remain intact")
    }

    @Test("只能查看时（记录来自更新版本）：不扫描、不反复失败，也不会把「只能查看」的说明换成扫描失败")
    func readOnlyStorageDoesNotScan() async throws {
        let directory = try TestDirectory(name: "readonly-scan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("keep.txt", daysAgo: 30)
        var snapshot = RepositorySnapshot()
        snapshot.grants = [makeGrant(for: directory)]
        let repository = InMemoryRepository(snapshot)
        let notice = "整理记录文件由更新版本的 Tidy Mac 写入。为避免丢失新版本的数据，这次只能查看、不能整理，请先更新应用。你的文件没有被改动。"
        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(1)
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(), thresholds: thresholds,
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            storageIssue: notice, startupNotice: notice, automaticallyBootstrap: false
        )

        await model.bootstrap()
        await model.waitUntilIdle()

        // 扫描会把结果写回记录：只读时每次都会失败，失败提示还会盖掉「只能查看」的说明。
        #expect(model.scansStarted == 0, "只读时不该启动会写库的扫描")
        #expect(model.banner?.text == notice)
        #expect(model.lastScanIssue == nil, "不能留下「扫描失败」")

        // 定时检查每分钟调用一次：同样不能再启动扫描。
        model.runScheduledScanIfNeeded()
        await model.waitUntilIdle()
        #expect(model.scansStarted == 0)
        #expect(model.banner?.text == notice)

        // 开启前的预览要基于一次已完成的扫描：只读时它永远完成不了，直接说「还没扫描完」，不要白等。
        #expect(await model.prepareAutoSortPreview() == .scanIncomplete)
        #expect(model.scansStarted == 0)
    }

    @Test("只读启动（记录来自更新版本）不能清掉用户的自动整理同意：下次正常启动时它还应该在")
    func readOnlyStartKeepsAutoSortConsent() async throws {
        let directory = try TestDirectory(name: "readonly-consent-\(UUID().uuidString)")
        defer { directory.cleanup() }
        var snapshot = RepositorySnapshot()
        snapshot.grants = [makeGrant(for: directory)]
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let store = InMemorySettingsStore(settings)
        let notice = "整理记录文件由更新版本的 Tidy Mac 写入。为避免丢失新版本的数据，这次只能查看、不能整理，请先更新应用。你的文件没有被改动。"
        let model = AppModel(
            repository: InMemoryRepository(snapshot), access: TemporaryDirectoryAccess(),
            settingsStore: store, watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            storageIssue: notice, startupNotice: notice, automaticallyBootstrap: false
        )

        await model.bootstrap()
        await model.waitUntilIdle()

        // 记录还在（只是这次不能写），「始终忽略」等决定也都在：不该当成记录丢了再问一遍。
        #expect(store.load().autoSortDecided, "只读启动不是记录丢失，不能把同意清掉")
        #expect(store.load().autoSortEnabled)
        #expect(store.load().autoSortConsentPath == directory.root.path)
    }

    @Test("窗口 ID 勾选能创建归档计划并真实移动，未勾选文件不变")
    func windowSelectionArchivesOnlySelectedIDs() async throws {
        let directory = try TestDirectory(name: "window-selection-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("selected.png", contents: "selected-image")
        try directory.writeFile("untouched.png", contents: "untouched-image")
        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let item = try #require(model.reviewItems.first { $0.file.displayName == "selected.png" })
        // 与窗口完全相同：只有 ID 集合发生变化，ReviewItem 初始字段仍为 false。
        #expect(!item.isSelected)
        let plan = try model.makePlan(action: .archive, selectedIDs: [item.id])
        #expect(plan.items.count == 1)
        #expect(plan.items.first?.fileID == item.file.id)
        let outcome = await model.execute(plan)
        #expect(outcome?.plan.succeededCount == 1)
        #expect(directory.contents(of: "图片/selected.png") == "selected-image")
        #expect(!directory.exists("selected.png"))
        #expect(directory.contents(of: "untouched.png") == "untouched-image")
        #expect(model.reviewItems.map(\.file.displayName) == ["untouched.png"])
        #expect(model.overview.reviewable == 1)
    }

    @Test("窗口批量类别能用于人工判断文件，废纸篓计划使用同一组 ID")
    func windowSelectionRespectsCategoryOverridesAndTrash() async throws {
        let directory = try TestDirectory(name: "window-category-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("first.pdf")
        try directory.writeFile("second.pdf")
        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let ids = Set(model.reviewItems.map(\.id))
        #expect(ids.count == 2)
        let overrides = Dictionary(uniqueKeysWithValues: ids.map { ($0, ArchiveCategories.work.id) })
        let archive = try model.makePlan(action: .archive, selectedIDs: ids, categoryOverrides: overrides)
        #expect(archive.items.count == 2)
        #expect(archive.items.allSatisfy { $0.targetRelativePath?.hasPrefix("已归档/工作文档/") == true })
        let trash = try model.makePlan(action: .trash, selectedIDs: ids)
        #expect(trash.items.count == 2)
        #expect(Set(trash.items.map(\.fileID)) == ids)
        // 预览计划不执行，文件仍在原位。
        #expect(directory.exists("first.pdf"))
        #expect(directory.exists("second.pdf"))
        #expect(!directory.exists("已归档"))
    }

    @Test("一批归档可以混合类别：每项各进各的目录")
    func mixedCategoryBatchArchivesEachFileIntoItsOwnFolder() async throws {
        let directory = try TestDirectory(name: "mixed-category-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("photo.png")
        try directory.writeFile("invoice.pdf")
        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let items = model.reviewItems
        #expect(items.count == 2)
        var overrides: [UUID: String] = [:]
        for item in items {
            overrides[item.id] = item.file.displayName == "photo.png"
                ? FileKind.images.categoryID
                : FileKind.documents.categoryID
        }

        let plan = try model.makePlan(
            action: .archive,
            selectedIDs: Set(items.map(\.id)),
            categoryOverrides: overrides
        )
        // 混合批次不挂单一类别，每项自己带类别。
        #expect(plan.targetCategoryID == nil)
        #expect(Set(plan.items.compactMap(\.categoryID)) == [FileKind.images.categoryID, FileKind.documents.categoryID])
        #expect(Set(plan.items.compactMap(\.targetRelativePath)) == [
            "\(FileKind.images.directoryName)/photo.png",
            "\(FileKind.documents.directoryName)/invoice.pdf"
        ])

        let outcome = await model.execute(plan)
        #expect(outcome?.plan.succeededCount == 2)
        #expect(directory.contents(of: "\(FileKind.images.directoryName)/photo.png") == "sample")
        #expect(directory.contents(of: "\(FileKind.documents.directoryName)/invoice.pdf") == "sample")
        #expect(!directory.exists("photo.png"))
        #expect(!directory.exists("invoice.pdf"))

        // 记账记录与去向地图必须按各自条目的类别记录，而不是退化成计划级 nil。
        let records = model.records
        #expect(records.count == 2)
        let byName = Dictionary(uniqueKeysWithValues: records.map { ($0.originalDisplayName, $0) })
        #expect(byName["photo.png"]?.categoryID == FileKind.images.categoryID)
        #expect(byName["invoice.pdf"]?.categoryID == FileKind.documents.categoryID)

        let destinations = Whereabouts.destinations(from: records, grantID: records.first?.grantID)
        let kindByFolder = Dictionary(uniqueKeysWithValues: destinations.map { ($0.relativePath, $0.kind) })
        #expect(kindByFolder[FileKind.images.directoryName] == .images)
        #expect(kindByFolder[FileKind.documents.directoryName] == .documents)
    }

    @Test("混合类别批次中含未知或已移除类别的条目会被跳过，其余条目照常完成")
    func mixedCategoryBatchSkipsUnknownCategoryAndCompletesValidOnes() async throws {
        let directory = try TestDirectory(name: "mixed-unknown-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("photo.png", contents: "img")
        try directory.writeFile("orphan.pdf", contents: "doc")

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())

        let photoVersion = try FileInspection.version(at: directory.url("photo.png"))
        let orphanVersion = try FileInspection.version(at: directory.url("orphan.pdf"))
        let plan = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: nil,
            items: [
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "orphan.pdf",
                    targetRelativePath: "旧类别/orphan.pdf",
                    categoryID: "removed.legacy.category",
                    expectedVersion: orphanVersion
                ),
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "photo.png",
                    targetRelativePath: "\(FileKind.images.directoryName)/photo.png",
                    categoryID: FileKind.images.categoryID,
                    expectedVersion: photoVersion
                ),
            ],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )

        let outcome = try await executor.execute(plan: plan, grant: grant)
        #expect(outcome.plan.succeededCount == 1)
        #expect(outcome.plan.skippedCount == 1)
        #expect(directory.exists("orphan.pdf"))
        #expect(!directory.exists("photo.png"))
        #expect(directory.contents(of: "\(FileKind.images.directoryName)/photo.png") == "img")

        let records = await repository.snapshot().records
        #expect(records.count == 2)
        let orphanRecord = try #require(records.first { $0.originalDisplayName == "orphan.pdf" })
        #expect(orphanRecord.status == .skipped)
        #expect(orphanRecord.issue == .targetDirectoryUnavailable)
        let photoRecord = try #require(records.first { $0.originalDisplayName == "photo.png" })
        #expect(photoRecord.status == .succeeded)
        #expect(photoRecord.categoryID == FileKind.images.categoryID)
    }

    @Test("旧版计划的条目缺少 categoryID 时仍可解码，执行器回落到计划级 targetCategoryID")
    func legacyPlanWithoutItemCategoryIDDecodesAndFallsBack() async throws {
        let directory = try TestDirectory(name: "legacy-plan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("legacy.pdf", contents: "old")

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let version = try FileInspection.version(at: directory.url("legacy.pdf"))

        let template = OperationPlan(
            grantID: grant.id,
            action: .archive,
            targetCategoryID: FileKind.documents.categoryID,
            items: [
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "legacy.pdf",
                    targetRelativePath: "\(FileKind.documents.directoryName)/legacy.pdf",
                    categoryID: FileKind.documents.categoryID,
                    expectedVersion: version
                )
            ],
            status: .confirmed,
            createdAt: Date(),
            confirmedAt: Date()
        )
        // 去掉条目里的 categoryID，模拟 0.3.2 之前落盘的旧计划 JSON。
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as? [String: Any])
        var rawItems = try #require(json["items"] as? [[String: Any]])
        rawItems[0].removeValue(forKey: "categoryID")
        json["items"] = rawItems
        let decoded = try JSONDecoder().decode(OperationPlan.self, from: JSONSerialization.data(withJSONObject: json))

        #expect(decoded.targetCategoryID == FileKind.documents.categoryID)
        #expect(decoded.items.first?.categoryID == nil)

        let executor = OperationExecutor(repository: repository, access: TemporaryDirectoryAccess())
        let outcome = try await executor.execute(plan: decoded, grant: grant)
        #expect(outcome.plan.succeededCount == 1)
        #expect(directory.contents(of: "\(FileKind.documents.directoryName)/legacy.pdf") == "old")

        let record = try #require(await repository.snapshot().records.first)
        #expect(record.categoryID == FileKind.documents.categoryID)
    }

    @Test("窗口空选、过期 ID、被保留文件均不能生成执行计划")
    func windowSelectionRejectsUnavailableItems() async throws {
        let directory = try TestDirectory(name: "window-invalid-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("photo.png")
        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let item = try #require(model.reviewItems.first)
        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .archive, selectedIDs: [])
        }
        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .trash, selectedIDs: [UUID()])
        }
        await model.applyDecision(.keep, to: item)
        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .archive, selectedIDs: [item.id])
        }
        #expect(directory.exists("photo.png"))
    }

    /// 关闭自动整理：这些用例手工构造计划，不希望文件被自动移走。
    private static func autoSortOff() -> AppSettings {
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        return settings
    }

    private func makeModel(
        in directory: TestDirectory,
        bannerDismissDelay: Duration = .seconds(8)
    ) -> AppModel {
        let repository = InMemoryRepository()
        return AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            bannerDismissDelay: bannerDismissDelay
        )
    }

    /// 等待扫描完成（扫描在 Task 中进行）。
    /// 等待扫描完成。
    ///
    /// 必须同时等 `bootstrap()` 结束：它在尾部会自行触发一次扫描，
    /// 如果只盯着一次 `isScanning` 起落，可能与启动扫描交错，
    /// 造成"扫描已完成但列表仍为空"的偶发失败。
    private func waitForScan(_ model: AppModel, timeout: TimeInterval = 10) async throws {
        // 等启动流程与所有已开始的扫描都结束；扫描很快时观察不到 isScanning 为 true。
        await requireIdle(model, timeout: timeout)
    }

    @Test("成功提示自动消失，警告保留")
    func operationBannerDismissal() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let model = makeModel(in: directory, bannerDismissDelay: .milliseconds(40))
        await requireIdle(model)

        model.banner = AppModel.Banner(level: .info, text: "Archived")
        await model.bannerDismissTask?.value
        #expect(model.banner == nil)

        model.banner = AppModel.Banner(level: .info, text: "Archived")
        let staleDismissTask = model.bannerDismissTask
        let warning = AppModel.Banner(level: .warning, text: "Needs review")
        model.banner = warning
        #expect(model.bannerDismissTask == nil)
        await staleDismissTask?.value
        #expect(model.banner == warning)
    }

    @Test("授权 → 扫描 → 生成建议，初始零选中")
    func fullScanFlow() async throws {
        let directory = try TestDirectory(name: "flow-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try directory.writeFile("invoice_oct.pdf", daysAgo: 20)
        try directory.writeFile("ExampleApp.dmg", daysAgo: 20)
        try directory.writeFile("assets.zip", daysAgo: 20)
        try directory.writeFile("photo.png", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        #expect(model.grant != nil)

        model.startScan()
        try await waitForScan(model)

        // 四个文件都应生成建议，且全部未选中。
        #expect(model.reviewItems.count == 4)
        #expect(model.reviewItems.allSatisfy { !$0.isSelected })

        let kinds = model.reviewItems.map(\.suggestion.kind)
        // dmg 与 zip 进入待检查清单，不判断可删除。
        #expect(kinds.filter { $0 == .reviewTemporary }.count == 2)
        // 图片建议归档到图片类别。
        #expect(kinds.contains(.archive(categoryID: ArchiveCategories.images.id)))
        // PDF 没有语义证据，交给用户判断。
        #expect(kinds.contains(.needsReview))

        // 概览计数与列表一致。
        let overview = model.overview
        #expect(overview.reviewable == 4)
        #expect(overview.temporaryItems == 2)
        #expect(overview.needsDecision == 1)
    }

    @Test("归档流程：构造计划 → 执行 → 文件移动 → 记录可查")
    func archiveFlow() async throws {
        let directory = try TestDirectory(name: "archive-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let name = try directory.writeFile("photo.png", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        guard var item = model.reviewItems.first(where: { $0.file.displayName == name }) else {
            Issue.record("应生成图片建议")
            return
        }
        item.isSelected = true

        let plan = try model.makePlan(action: .archive, selected: [item], categoryID: nil)
        #expect(plan.items.count == 1)
        // 目标应在授权目录内的归档子目录。
        #expect(plan.items[0].targetRelativePath?.hasPrefix("图片/") == true)

        let outcome = await model.execute(plan)
        #expect(outcome?.plan.items.first?.status == .succeeded)

        #expect(!directory.exists(name))
        #expect(directory.exists("图片/\(name)"))

        // 记录可查，并能列出恢复候选。
        #expect(model.records.count == 1)
        #expect(model.records.first?.originalDisplayName == name)
        #expect(model.restoreCandidates.first?.availability.isAvailable == true)
    }

    @Test("保留决策后文件不再出现在待处理列表")
    func keepDecisionRemovesFromList() async throws {
        let directory = try TestDirectory(name: "keep-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("ExampleApp.dmg", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        guard let item = model.reviewItems.first else {
            Issue.record("应有建议")
            return
        }
        await model.applyDecision(.keep, to: item)

        // 被抑制的项仍在列表里（可查看），但 suppression 已设置。
        let after = model.reviewItems.first { $0.id == item.id }
        #expect(after?.suppression == .keep)
        // 概览只统计未被抑制的项。
        #expect(model.overview.reviewable == 0)
        // 文件没有被移动。
        #expect(directory.exists("ExampleApp.dmg"))
    }

    @Test("忽略后不可再被选中归档，撤销后恢复")
    func ignoreAndUndo() async throws {
        let directory = try TestDirectory(name: "ignore-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("assets.zip", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        guard let item = model.reviewItems.first else {
            Issue.record("应有建议")
            return
        }
        await model.applyDecision(.ignore, to: item)
        #expect(model.reviewItems.first?.suppression == .ignore)

        await model.undoIgnore(fileID: item.file.id)
        #expect(model.reviewItems.first?.suppression == nil)
    }

    @Test("需要判断的文件没有选类别时不能归档")
    func needsReviewRequiresCategory() async throws {
        let directory = try TestDirectory(name: "needs-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("mystery.pdf", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        guard var item = model.reviewItems.first else {
            Issue.record("应有建议")
            return
        }
        #expect(item.suggestion.kind == .needsReview)
        #expect(!item.canArchive)

        item.isSelected = true
        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .archive, selected: [item], categoryID: nil)
        }

        // 明确指定类别后才允许。
        item.overriddenCategoryID = ArchiveCategories.work.id
        let plan = try model.makePlan(action: .archive, selected: [item], categoryID: ArchiveCategories.work.id)
        #expect(plan.items[0].targetRelativePath == "已归档/工作文档/mystery.pdf")
    }

    @Test("空选择不能生成计划")
    func emptySelectionCannotCreatePlan() async throws {
        let directory = try TestDirectory(name: "empty-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        #expect(throws: AppModel.PlanError.self) {
            _ = try model.makePlan(action: .archive, selected: [], categoryID: nil)
        }
    }

    @Test("未授权时扫描不启动，也不产生记录")
    func scanWithoutGrantDoesNothing() async throws {
        let directory = try TestDirectory(name: "nogrant-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 20)

        let model = makeModel(in: directory)
        #expect(model.grant == nil)

        model.startScan()
        try await Task.sleep(for: .milliseconds(300))

        #expect(!model.isScanning)
        #expect(model.reviewItems.isEmpty)
        #expect(directory.exists("a.pdf"))
    }

    @Test("归档后可通过历史记录恢复")
    func restoreFlowThroughModel() async throws {
        let directory = try TestDirectory(name: "restore-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let name = try directory.writeFile("photo.png", contents: "image-bytes", daysAgo: 20)

        let model = makeModel(in: directory)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        guard var item = model.reviewItems.first(where: { $0.file.displayName == name }) else {
            Issue.record("应有图片建议")
            return
        }
        item.isSelected = true
        let plan = try model.makePlan(action: .archive, selected: [item], categoryID: nil)
        _ = await model.execute(plan)

        #expect(!directory.exists(name))
        guard let candidate = model.restoreCandidates.first(where: {
            $0.record.originalDisplayName == name
        }) else {
            Issue.record("应出现恢复候选")
            return
        }
        #expect(candidate.availability.isAvailable)

        await model.restore(candidate)

        // 恢复后：原位置有文件，归档位置不再有。
        #expect(directory.exists(name))
        #expect(directory.contents(of: name) == "image-bytes")
        #expect(!directory.exists("图片/\(name)"))
        try await waitForScan(model)
        let restored = try #require(model.reviewItems.first { $0.file.displayName == name })
        #expect(restored.file.version == (try FileInspection.version(at: directory.url(name))))
        let secondPlan = try model.makePlan(action: .archive, selectedIDs: [restored.id])
        let secondOutcome = await model.execute(secondPlan)
        #expect(secondOutcome?.plan.succeededCount == 1)
    }

    @Test("自动整理关闭时恢复文件，之后开启自动整理并清除历史：文件不被自动搬走，仍可手动归档")
    func restoreWithAutoSortOffSurvivesHistoryClearAndAllowsManualArchive() async throws {
        let directory = try TestDirectory(name: "restore-off-clear-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "keep-at-top", daysAgo: 30)
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/Chrome Passwords.csv", contents: "url,user,pw", daysAgo: 30)

        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: repository,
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
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(directory.exists("文档/a.pdf"))
        #expect(directory.exists("安全箱/Chrome Passwords.csv"))

        // 关闭自动整理后恢复 a.pdf，并把 Chrome Passwords.csv 手动拖回「文档」。
        await model.setAutoSortEnabled(false)
        let candidate = try #require(model.restoreCandidates.first {
            $0.record.originalDisplayName == "a.pdf" && $0.availability.isAvailable
        })
        await model.restore(candidate)
        try await waitForScan(model)
        #expect(directory.exists("a.pdf"))

        try FileManager.default.moveItem(
            at: directory.url("安全箱/Chrome Passwords.csv"),
            to: directory.url("文档/Chrome Passwords.csv")
        )

        // 重新开启自动整理，然后清除操作历史并重扫。
        model.updateSettings {
            $0.autoSortEnabled = true
            $0.autoSortDecided = true
            $0.autoSortConsentPath = directory.root.path
        }
        await model.clearOperationHistory()
        #expect(model.records.isEmpty)

        model.startScan()
        try await waitForScan(model)

        // 恢复过的文件和用户自己挪出安全箱的文件都不会在清除历史后被再次自动搬走。
        #expect(directory.exists("a.pdf"))
        #expect(!directory.exists("文档/a.pdf"))
        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))

        // 恢复的文件仍显示在整理建议列表里，且未被抑制，可以手动归档。
        let item = try #require(model.reviewItems.first { $0.file.displayName == "a.pdf" })
        #expect(item.suppression == nil)
        #expect(item.isNoAutoSort)
        let plan = try model.makePlan(
            action: .archive,
            selectedIDs: [item.id],
            categoryOverrides: [item.id: ArchiveCategories.work.id]
        )
        #expect(plan.items.count == 1)
    }

    @Test("自动整理开启时恢复文件，点击允许自动整理后文件在下一次运行中被自动整理")
    func restoreThenAllowAutoSortMovesFileOnNextRun() async throws {
        let directory = try TestDirectory(name: "restore-allow-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "sortable", daysAgo: 30)

        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: repository,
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
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(directory.exists("文档/report.pdf"))

        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })
        await model.restore(candidate)
        try await waitForScan(model)
        #expect(directory.exists("report.pdf"))
        #expect(!directory.exists("文档/report.pdf"))

        let item = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        #expect(item.isNoAutoSort)
        #expect(item.suppression == nil)

        await model.allowAutoSort(for: item)
        try await waitForScan(model)

        #expect(!directory.exists("report.pdf"))
        #expect(directory.exists("文档/report.pdf"))
        let decisions = await repository.snapshot().decisions
        #expect(!decisions.contains { $0.kind == .noAutoSort })
    }

    @Test("从分类目录拿回顶层并在顶层改名：只记一条 noAutoSort、不记 ignore，手动归档不受阻")
    func returnToTopLevelThenRenameCreatesSingleNoAutoSortAndAllowsManualArchive() async throws {
        let directory = try TestDirectory(name: "return-rename-manual-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("notes.pdf", contents: "notes-body", daysAgo: 30)

        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        // 先手动归档 notes.pdf。
        let initial = try #require(model.reviewItems.first { $0.file.displayName == "notes.pdf" })
        let archivePlan = try model.makePlan(
            action: .archive,
            selectedIDs: [initial.id],
            categoryOverrides: [initial.id: ArchiveCategories.work.id]
        )
        let outcome = await model.execute(archivePlan)
        #expect(outcome?.plan.succeededCount == 1)
        let archivedPath = try #require(outcome?.plan.items.first?.actualRelativePath)

        // 用户把文件从归档目录拖回顶层。
        try FileManager.default.moveItem(
            at: directory.url(archivedPath),
            to: directory.url("notes.pdf")
        )
        model.startScan()
        try await waitForScan(model)

        // 在顶层改名后再次扫描。
        try FileManager.default.moveItem(
            at: directory.url("notes.pdf"),
            to: directory.url("notes-final.pdf")
        )
        model.startScan()
        try await waitForScan(model)

        let decisions = await repository.snapshot().decisions
        #expect(decisions.filter { $0.kind == .noAutoSort }.count == 1)
        #expect(decisions.filter { $0.kind == .ignore }.isEmpty)

        let returned = try #require(model.reviewItems.first { $0.file.displayName == "notes-final.pdf" })
        #expect(returned.suppression == nil)
        #expect(returned.isNoAutoSort)

        let rearchivePlan = try model.makePlan(
            action: .archive,
            selectedIDs: [returned.id],
            categoryOverrides: [returned.id: ArchiveCategories.work.id]
        )
        #expect(rearchivePlan.items.count == 1)
    }

    @Test("noAutoSort 决策不会在 ReviewComposer 输出里表现为被抑制")
    func noAutoSortIsNotSuppressedInReviewComposer() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let grantID = UUID()
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: 99),
            size: 128,
            modifiedAt: now,
            statusChangedAt: now
        )
        let file = FileRecord(
            id: UUID(),
            grantID: grantID,
            relativePath: "photo.png",
            displayName: "photo.png",
            version: version,
            contentTypeIdentifier: "public.png",
            byteCount: 128,
            firstSeenAt: now,
            lastSeenAt: now,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
        let suggestion = Suggestion(
            fileID: file.id,
            fileVersion: version,
            kind: .archive(categoryID: ArchiveCategories.images.id),
            source: .rule,
            rationale: "图片",
            createdAt: now
        )
        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .noAutoSort,
            expiresAt: nil,
            createdAt: now
        )

        let composer = ReviewComposer(clock: MutableDateProvider(now))
        #expect(composer.suppression(for: file, decisions: [decision]) == nil)

        let items = composer.compose(
            files: [file],
            suggestions: [suggestion],
            decisions: [decision],
            grantID: grantID
        )
        #expect(items.count == 1)
        #expect(items[0].suppression == nil)
        #expect(items[0].isNoAutoSort)
    }

    @Test("UserDecision 的 noAutoSort 支持 Codable 往返序列化")
    func noAutoSortDecisionCodableRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let version = FileVersion(
            identity: FileIdentity(deviceID: 7, fileID: 42),
            size: 512,
            modifiedAt: now,
            statusChangedAt: now
        )
        let original = UserDecision(
            fileID: UUID(),
            fileVersion: version,
            kind: .noAutoSort,
            expiresAt: nil,
            createdAt: now
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(UserDecision.self, from: data)
        #expect(decoded == original)
        #expect(decoded.kind == .noAutoSort)
        #expect(decoded.expiresAt == nil)
    }

    @Test("ReviewComposer.uncategorizedCount 只统计既无建议类别也没有手动指定类别的选中项")
    func uncategorizedCountMatchesMissingCategory() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let grantID = UUID()
        func makeItem(name: String, fileID: UInt64, kind: SuggestionKind) -> ReviewItem {
            let version = FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: fileID),
                size: 128, modifiedAt: now, statusChangedAt: now
            )
            let file = FileRecord(
                id: UUID(), grantID: grantID, relativePath: name, displayName: name,
                version: version, contentTypeIdentifier: nil, byteCount: 128,
                firstSeenAt: now, lastSeenAt: now, archivedRelativePath: nil, isPresentAtSource: true
            )
            let suggestion = Suggestion(
                fileID: file.id, fileVersion: version, kind: kind,
                source: .rule, rationale: "测试", createdAt: now
            )
            return ReviewItem(file: file, suggestion: suggestion, isSelected: true, overriddenCategoryID: nil, suppression: nil)
        }

        let suggested = makeItem(name: "photo.png", fileID: 1, kind: .archive(categoryID: ArchiveCategories.images.id))
        let overridden = makeItem(name: "mystery1.bin", fileID: 2, kind: .needsReview)
        let missing = makeItem(name: "mystery2.bin", fileID: 3, kind: .needsReview)
        let overrides = [overridden.id: ArchiveCategories.work.id]

        #expect(ReviewComposer.uncategorizedCount(selected: [suggested, overridden, missing], overrides: overrides) == 1)
        #expect(ReviewComposer.uncategorizedCount(selected: [suggested, overridden], overrides: overrides) == 0)
        #expect(ReviewComposer.uncategorizedCount(selected: [], overrides: overrides) == 0)
    }

    @Test("授权失效时执行计划：提示去重新授权，而不是说「文件状态已变化」")
    func executingWithAnInactiveGrantAsksForReauthorization() async throws {
        let directory = try TestDirectory(name: "stale-execute-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf")

        let access = SwitchableStaleAccess()
        let model = AppModel(
            repository: InMemoryRepository(),
            access: access,
            thresholds: .default,
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        let item = try #require(model.reviewItems.first)

        // 外接盘拔掉／权限被收回：下一次扫描把授权标记为失效，旧列表还在。
        access.isStale = true
        model.startScan()
        try await waitForScan(model)
        #expect(model.grant?.status == .stale)
        #expect(model.reviewItems.map(\.file.displayName) == ["report.pdf"])

        let plan = try model.makePlan(action: .trash, selectedIDs: [item.id])
        let outcome = await model.execute(plan)
        #expect(outcome == nil)
        #expect(model.banner?.text == "无法访问该目录，请重新授权后再整理。")
        // 一个文件都没动。
        #expect(directory.exists("report.pdf"))
    }

    @Test("一次忽略一批文件只写一次状态文件，列表也只重建一次")
    func batchDecisionWritesStateOnce() async throws {
        let directory = try TestDirectory(name: "batch-decision-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...5 {
            try directory.writeFile("note\(index).pdf", daysAgo: 30)
        }
        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        let targets = model.reviewItems
        #expect(targets.count == 5)

        let before = repository.writeCount
        await model.applyDecision(.ignore, to: targets)
        // 一批只提交一次状态（旧代码逐条保存：5 个文件就是 5 次以上整文件重写）。
        #expect(repository.writeCount - before <= 2, "一次忽略一批文件不该每个文件重写一次状态文件")
        #expect(model.reviewItems.allSatisfy { $0.suppression == .ignore })
        let stored = await repository.snapshot().decisions
        #expect(stored.filter { $0.kind == .ignore }.count == 5)
    }

    @Test("清除操作记录保护多个手动归档文件时批量保存决策，不逐条重写状态")
    func clearOperationHistoryBatchesProtectedDecisions() async throws {
        let directory = try TestDirectory(name: "clear-batch-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...5 {
            try directory.writeFile("report-\(index).pdf", contents: "manual-\(index)", daysAgo: 30)
        }
        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        let selected = Set(model.reviewItems.map(\.id))
        #expect(selected.count == 5)
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()
        #expect(model.records.count == 5)

        let before = repository.writeCount
        await model.clearOperationHistory()
        // 1 次 saveDecisions + 1 次 clearOperationHistory（旧代码会逐条 saveDecision，至少 6 次）。
        #expect(repository.writeCount - before == 2, "清除操作记录应批量保存保护决策，而不是每个文件重写一次")
        #expect(model.records.isEmpty)
        let protected = await repository.snapshot().decisions.filter { $0.kind == .noAutoSort }
        #expect(protected.count == 5)
    }

    @Test("清除操作记录会连同其他或已移除授权目录一起删除，对话框与按钮可用状态要如实反映")
    func clearHistoryStateAndWarningCoverHiddenAndNoGrantCases() async throws {
        let dirA = try TestDirectory(name: "clear-hidden-a-\(UUID().uuidString)")
        let dirB = try TestDirectory(name: "clear-hidden-b-\(UUID().uuidString)")
        defer {
            dirA.cleanup()
            dirB.cleanup()
        }
        try dirA.writeFile("a.pdf", contents: "alpha", daysAgo: 30)

        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.refreshFromRepository()
        #expect(!model.hasAnyOperationHistory)
        #expect(!model.hasRecordsOutsideCurrentGrant)
        #expect(!HistoryWindow.canClearHistory(
            hasAnyOperationHistory: model.hasAnyOperationHistory,
            isReconcilingHistory: model.isReconcilingHistory,
            isExecuting: model.isExecuting
        ))

        await model.authorize(url: dirA.root)
        model.startScan()
        try await waitForScan(model)
        let selected = Set(model.reviewItems.map(\.id))
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()

        #expect(model.hasAnyOperationHistory)
        #expect(!model.hasRecordsOutsideCurrentGrant)
        #expect(!HistoryWindow.clearHistoryMessage(includesHiddenGrants: false).contains("其他文件夹"))
        #expect(HistoryWindow.canClearHistory(
            hasAnyOperationHistory: model.hasAnyOperationHistory,
            isReconcilingHistory: model.isReconcilingHistory,
            isExecuting: model.isExecuting
        ))

        // 移除授权后没有当前目录：hasRecordsInOtherGrants 为 false，但仍必须提示会永久删除隐藏记录且菜单可用。
        await model.removeGrant()
        #expect(model.grant == nil)
        #expect(model.hasRetiredGrants)
        #expect(!model.hasRecordsInOtherGrants)
        #expect(model.hasRecordsOutsideCurrentGrant)
        #expect(model.hasAnyOperationHistory)
        let warning = HistoryWindow.clearHistoryMessage(
            includesHiddenGrants: model.hasRetiredGrants
                || model.hasRecordsInOtherGrants
                || model.hasRecordsOutsideCurrentGrant
        )
        #expect(warning.contains("永久删除"))
        #expect(warning.contains("其他文件夹"))
        #expect(warning.contains("已移除授权文件夹"))
        #expect(HistoryWindow.canClearHistory(
            hasAnyOperationHistory: model.hasAnyOperationHistory,
            isReconcilingHistory: model.isReconcilingHistory,
            isExecuting: model.isExecuting
        ))

        // 切到目录 B 后：当前目录为空，但 A 的记录仍在。
        await model.authorize(url: dirB.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.records.isEmpty)
        #expect(model.hasRecordsInOtherGrants)
        #expect(model.hasRecordsOutsideCurrentGrant)
        #expect(model.hasAnyOperationHistory)

        // 清除后全部清空，菜单禁用。
        await model.clearOperationHistory()
        #expect(!model.hasAnyOperationHistory)
        #expect(!model.hasRecordsOutsideCurrentGrant)
        #expect(!model.hasRecordsInOtherGrants)
        #expect(!HistoryWindow.canClearHistory(
            hasAnyOperationHistory: model.hasAnyOperationHistory,
            isReconcilingHistory: model.isReconcilingHistory,
            isExecuting: model.isExecuting
        ))
    }

    @Test("批量恢复最近一批：全部放回只重扫一次、只弹一条提示，且不会再被自动整理")
    func restoreBatchRestoresAllWithSingleScanAndSingleBanner() async throws {
        let directory = try TestDirectory(name: "batch-restore-all-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...3 {
            try directory.writeFile("doc-\(index).pdf", contents: "body-\(index)", daysAgo: 30)
        }
        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        for index in 1...3 {
            #expect(directory.exists("文档/doc-\(index).pdf"))
        }
        let batch = try #require(model.latestRestoreBatch)
        #expect(batch.available.count == 3)
        #expect(batch.unavailable.isEmpty)

        var toastCount = 0
        model.onMovesCompleted = { _ in toastCount += 1 }
        let scansBefore = model.scansStarted

        let result = await model.restoreBatch(batch.available)
        await model.waitUntilIdle()

        #expect(result.restoredCount == 3)
        #expect(result.skippedCount == 0)
        #expect(!result.stoppedByUser)
        #expect(!result.loggingFailed)
        #expect(model.scansStarted - scansBefore == 1)
        #expect(toastCount == 0)
        #expect(model.banner?.level == .info)
        #expect(model.banner?.text.contains("3") == true)
        #expect(model.latestRestoreBatch == nil)

        for index in 1...3 {
            #expect(directory.exists("doc-\(index).pdf"))
            #expect(!directory.exists("文档/doc-\(index).pdf"))
        }
        let holds = await repository.snapshot().decisions.filter { $0.kind == .noAutoSort }
        #expect(holds.count == 3)
    }

    @Test("批量恢复按最近一次自动整理的多计划批次定位，不被单条恢复记录覆盖")
    func latestRestoreBatchTracksMultiPlanAutoSortAcrossSingleRestore() async throws {
        let directory = try TestDirectory(name: "batch-restore-multiplan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "pdf", daysAgo: 30)
        try directory.writeFile("photo.png", contents: "png", daysAgo: 30)

        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let initialBatch = try #require(model.latestRestoreBatch)
        #expect(initialBatch.planIDs.count == 2)
        #expect(initialBatch.available.count == 2)

        let first = try #require(initialBatch.available.first)
        await model.restore(first)
        try await waitForScan(model)

        let remainingBatch = try #require(model.latestRestoreBatch)
        #expect(remainingBatch.planIDs == initialBatch.planIDs)
        #expect(remainingBatch.available.count == 1)
        // 已经恢复的那个不是「已不能恢复」：不计入，也不会在确认框里当成失败列出来。
        #expect(remainingBatch.unavailable.isEmpty)
    }

    @Test("恢复一部分后再看这一批：已放回的不算进「已不能恢复」，也不会列成失败")
    func latestRestoreBatchIgnoresAlreadyRestoredFiles() async throws {
        let directory = try TestDirectory(name: "batch-restore-partial-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for name in ["a.pdf", "b.pdf", "c.pdf"] {
            try directory.writeFile(name, contents: "orig-\(name)", daysAgo: 30)
        }
        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let selected = Set(model.reviewItems.map(\.id))
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()

        let batch = try #require(model.latestRestoreBatch)
        #expect(batch.available.count == 3)

        // 先恢复其中两个，再看这一批：剩下 1 个可恢复，已恢复的 2 个不是「已不能恢复」。
        let result = await model.restoreBatch(Array(batch.available.prefix(2)))
        await model.waitUntilIdle()
        #expect(result.restoredCount == 2)

        let remaining = try #require(model.latestRestoreBatch)
        #expect(remaining.available.count == 1)
        #expect(remaining.unavailable.isEmpty)
    }

    @Test("批量恢复遇到同名冲突不覆盖，且中途停止后可继续恢复剩余文件")
    func restoreBatchHandlesCollisionAndStopsCleanlyForResume() async throws {
        let directory = try TestDirectory(name: "batch-restore-stop-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for name in ["a.pdf", "b.pdf", "c.pdf"] {
            try directory.writeFile(name, contents: "orig-\(name)", daysAgo: 30)
        }
        let mutator = FlakyMutator()
        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: mutator
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let selected = Set(model.reviewItems.map(\.id))
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()

        // 给 a.pdf 放一个新同名文件：恢复绝不能覆盖它。
        try directory.writeFile("a.pdf", contents: "new-content", daysAgo: 1)
        await model.refreshFromRepository()

        let batchBefore = try #require(model.latestRestoreBatch)
        #expect(batchBefore.available.count == 2)
        #expect(batchBefore.unavailable.count == 1)
        #expect(batchBefore.unavailable.first?.displayName == "a.pdf")

        // 在第一次恢复移动开始时暂停，确定性地触发停止，然后放行。
        final class MoveGate: @unchecked Sendable {
            private let lock = NSLock()
            private var _entered = false
            let release = DispatchSemaphore(value: 0)
            var entered: Bool {
                get { lock.withLock { _entered } }
                set { lock.withLock { _entered = newValue } }
            }
        }
        let gate = MoveGate()
        let restoreStartMove = mutator.moveCount + 1
        mutator.beforeMove = { call in
            guard call == restoreStartMove else { return }
            gate.entered = true
            gate.release.wait()
        }

        let firstRun = Task { await model.restoreBatch(batchBefore.available) }
        try await awaitCondition("等待批量恢复进入第一次移动") { gate.entered }
        model.stopExecution()
        gate.release.signal()
        let firstResult = await firstRun.value
        await model.waitUntilIdle()
        mutator.beforeMove = nil

        #expect(firstResult.stoppedByUser)
        #expect(firstResult.restoredCount == 1)
        #expect(firstResult.skippedCount == 1)
        #expect(model.banner?.level == .warning)
        #expect(directory.contents(of: "a.pdf") == "new-content")
        // 只有已放回的那 1 个文件保留了 noAutoSort；未开始的那 1 个已回滚。
        let holdsAfterStop = await repository.snapshot().decisions.filter { $0.kind == .noAutoSort }
        #expect(holdsAfterStop.count == 1)

        // 再点一次继续恢复剩下的 1 个。
        let batchResume = try #require(model.latestRestoreBatch)
        #expect(batchResume.available.count == 1)
        let resumeResult = await model.restoreBatch(batchResume.available)
        await model.waitUntilIdle()

        #expect(resumeResult.restoredCount == 1)
        #expect(resumeResult.skippedCount == 0)
        #expect(directory.contents(of: "b.pdf") == "orig-b.pdf")
        #expect(directory.contents(of: "c.pdf") == "orig-c.pdf")
        #expect(directory.contents(of: "a.pdf") == "new-content")
        #expect(model.latestRestoreBatch == nil)
    }

    @Test("重启后最近一批仍包含多类别自动整理的全部计划，且清除记录后一并清空")
    func latestRestoreBatchPersistsAcrossRelaunchForMultiCategoryAutoSort() async throws {
        let directory = try TestDirectory(name: "batch-restore-relaunch-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "pdf", daysAgo: 30)
        try directory.writeFile("photo.png", contents: "png", daysAgo: 30)
        try directory.writeFile("tool.dmg", contents: "dmg", daysAgo: 30)

        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let settingsStore = InMemorySettingsStore(settings)

        let firstModel = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: settingsStore, watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await firstModel.bootstrap()
        await firstModel.authorize(url: directory.root)
        firstModel.startScan()
        try await waitForScan(firstModel)

        let initialBatch = try #require(firstModel.latestRestoreBatch)
        #expect(initialBatch.planIDs.count == 3)
        #expect(initialBatch.available.count == 3)

        // 用同一仓储与设置存储重建模型，模拟重启应用。
        let relaunched = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: settingsStore, watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await relaunched.bootstrap()

        let restoredBatch = try #require(relaunched.latestRestoreBatch)
        #expect(restoredBatch.planIDs == initialBatch.planIDs)
        #expect(restoredBatch.available.count == 3)
        #expect(restoredBatch.unavailable.isEmpty)

        await relaunched.clearOperationHistory()
        #expect(settingsStore.load().lastMoveBatch == nil)
        #expect(relaunched.latestRestoreBatch == nil)
    }

    @Test("批量恢复在保存保护设置前就持有执行锁，并保留保存期间的停止信号")
    func restoreBatchHoldsLockAndPreservesStopDuringSaveDecisions() async throws {
        let directory = try TestDirectory(name: "batch-restore-lock-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "orig-a", daysAgo: 30)

        let base = InMemoryRepository()
        let repository = GatedSaveDecisionsRepository(base: base)
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let selected = Set(model.reviewItems.map(\.id))
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()

        let batch = try #require(model.latestRestoreBatch)
        #expect(batch.available.count == 1)

        // 第一轮：保存保护设置时暂停，断言执行锁已持有且停止信号不会被后续覆盖。
        repository.pauseNextSave = true
        let restoreTask = Task { await model.restoreBatch(batch.available) }
        try await awaitCondition("等待批量恢复进入 saveDecisions") { repository.saveEntered }

        #expect(model.isExecuting)
        model.stopExecution()
        repository.releaseSave()

        let stoppedResult = await restoreTask.value
        await model.waitUntilIdle()
        #expect(stoppedResult.stoppedByUser)
        #expect(stoppedResult.restoredCount == 0)
        #expect(stoppedResult.skippedCount == 1)
        #expect(!model.isExecuting)
        #expect(!directory.exists("a.pdf"))
        let holdsAfterStop = await base.snapshot().decisions.filter { $0.kind == .noAutoSort }
        #expect(holdsAfterStop.isEmpty)

        // 第二轮：saveDecisions 失败时 defer 仍会释放执行锁。
        repository.failNextSave = true
        let failedResult = await model.restoreBatch(batch.available)
        await model.waitUntilIdle()
        #expect(failedResult.loggingFailed)
        #expect(!model.isExecuting)
    }

    @Test("文件批次执行中退出被挡下且不影响 CleanupActivity.isBusy；结束后允许退出")
    func quitIsBlockedWhileAppModelIsExecutingWithoutPollutingCleanupActivity() async throws {
        let directory = try TestDirectory(name: "quit-guard-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "orig-a", daysAgo: 30)

        let base = InMemoryRepository()
        let repository = GatedSaveDecisionsRepository(base: base)
        let model = AppModel(
            repository: repository, access: TemporaryDirectoryAccess(),
            thresholds: .default, classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        let previousMovingFiles = AppDelegate.isMovingFiles
        defer { AppDelegate.isMovingFiles = previousMovingFiles }
        AppDelegate.isMovingFiles = { [weak model] in model?.isExecuting ?? false }
        let delegate = AppDelegate()

        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        let selected = Set(model.reviewItems.map(\.id))
        let overrides = Dictionary(uniqueKeysWithValues: selected.map { ($0, ArchiveCategories.work.id) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selected, categoryOverrides: overrides)
        _ = await model.execute(plan)
        await model.waitUntilIdle()

        let batch = try #require(model.latestRestoreBatch)
        repository.pauseNextSave = true
        let restoreTask = Task { await model.restoreBatch(batch.available) }
        try await awaitCondition("等待批量恢复进入 saveDecisions") { repository.saveEntered }

        var warned = 0
        #expect(model.isExecuting)
        #expect(AppDelegate.isMovingFiles())
        #expect(!CleanupActivity.isBusy, "AppModel 不应登记进全局 CleanupActivity")
        #expect(delegate.terminateReply(warn: { warned += 1 }) == .terminateCancel)
        #expect(warned == 1)

        repository.releaseSave()
        _ = await restoreTask.value
        await model.waitUntilIdle()
        #expect(!model.isExecuting)
        #expect(!AppDelegate.isMovingFiles())
        #expect(delegate.terminateReply(warn: { warned += 1 }) == .terminateNow)
        #expect(warned == 1)
    }
}

/// 可在 `saveDecisions` 处暂停并注入失败的仓储包装，用来确定性地测试批量恢复加锁时机。
private final class GatedSaveDecisionsRepository: Repository, @unchecked Sendable {
    private let base: InMemoryRepository
    private let lock = NSLock()
    private var _pauseNextSave = false
    private var _failNextSave = false
    private var _saveEntered = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(base: InMemoryRepository) {
        self.base = base
    }

    var pauseNextSave: Bool {
        get { lock.withLock { _pauseNextSave } }
        set {
            lock.withLock {
                _pauseNextSave = newValue
                if newValue { _saveEntered = false }
            }
        }
    }

    var failNextSave: Bool {
        get { lock.withLock { _failNextSave } }
        set { lock.withLock { _failNextSave = newValue } }
    }

    var saveEntered: Bool { lock.withLock { _saveEntered } }

    func releaseSave() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume()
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
    func saveDecisions(_ decisions: [UserDecision]) async throws {
        let shouldPause = lock.withLock { () -> Bool in
            guard _pauseNextSave else { return false }
            _pauseNextSave = false
            _saveEntered = true
            return true
        }
        if shouldPause {
            await withCheckedContinuation { cont in
                lock.withLock { continuation = cont }
            }
        }
        let shouldFail = lock.withLock { () -> Bool in
            guard _failNextSave else { return false }
            _failNextSave = false
            return true
        }
        if shouldFail {
            throw PersistenceError.writeFailed
        }
        try await base.saveDecisions(decisions)
    }
    func removeDecisions(forFileID fileID: UUID) async throws { try await base.removeDecisions(forFileID: fileID) }
    func removeDecision(id: UUID) async throws { try await base.removeDecision(id: id) }
    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeIgnoreDecisions(fileID: fileID, identity: identity)
    }
    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeDecisions(kind: kind, fileID: fileID, identity: identity)
    }
    func savePlan(_ plan: OperationPlan) async throws { try await base.savePlan(plan) }
    func updatePlan(_ plan: OperationPlan) async throws { try await base.updatePlan(plan) }
    func appendRecord(_ record: OperationRecord) async throws { try await base.appendRecord(record) }
    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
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

/// 授权还在、但目录已经进不去（外接盘拔掉）：用来验证「请重新授权」这条路径。
final class SwitchableStaleAccess: DirectoryAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var stale = false

    var isStale: Bool {
        get { lock.withLock { stale } }
        set { lock.withLock { stale = newValue } }
    }

    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        if isStale { throw DirectoryAccessError.bookmarkStale }
        return try TemporaryDirectoryAccess().beginAccess(grant: grant)
    }
}
