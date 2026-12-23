import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TidyMac

/// 「移到废纸篓」只移到测试自己的假废纸篓里，绝不碰真实的废纸篓与下载目录。
final class FakeTrashMutator: FileSystemMutating, @unchecked Sendable {
    let trash: URL
    private let base = POSIXFileSystemMutator()
    private(set) var trashed: [String] = []

    init(trash: URL) { self.trash = trash }

    func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }

    func moveToTrash(_ url: URL) throws -> URL {
        let target = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        trashed.append(url.lastPathComponent)
        return target
    }
}

/// 可以中途让「打开目录」失败的访问：模拟授权失效、外接盘拔掉。
final class SwitchableDirectoryAccess: DirectoryAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    var isFailing: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        if isFailing { throw DirectoryAccessError.denied }
        return try TemporaryDirectoryAccess().beginAccess(grant: grant)
    }
}

/// 清理的完整链路：扫描 → 勾选 → 再核对 → 执行器移到废纸篓 → 记录可恢复。
@MainActor
@Suite("清理：完整链路")
struct CleanupFlowTests {
    private func write(_ dir: TestDirectory, _ name: String, _ text: String, daysAgo: Double = 30) throws {
        let url = dir.root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)],
                                              ofItemAtPath: url.path)
    }

    private func makeModel(
        _ dir: TestDirectory, trash: TestDirectory, access: any DirectoryAccessing = TemporaryDirectoryAccess(),
        cleanupScan: CleanupScanRun? = nil,
        isSystemBusy: @escaping @Sendable () -> Bool = { false }
    ) async -> (AppModel, FakeTrashMutator) {
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let mutator = FakeTrashMutator(trash: trash.root)
        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(1)
        let model = AppModel(
            repository: InMemoryRepository(), access: access, thresholds: thresholds,
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: mutator, cleanupScan: cleanupScan,
            isSystemBusy: isSystemBusy
        )
        await model.bootstrap()
        await model.authorize(url: dir.root)
        model.startScan()
        await model.waitUntilIdle()
        return (model, mutator)
    }

    @Test("勾选的副本移到废纸篓、保留的那份不动，并留下可恢复的记录")
    func trashesSelectedDuplicates() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "报告.pdf", "same bytes")
        try write(dir, "报告 (1).pdf", "same bytes")
        try write(dir, "空.txt", "", daysAgo: 3)
        let (model, mutator) = await makeModel(dir, trash: trash)

        await model.scanForCleanup()
        let ids = model.cleanupReport.preselectedIDs
        #expect(ids == ["报告 (1).pdf", "空.txt"])

        let (plan, dropped) = try await model.makeCleanupPlan(model.prepareCleanup(ids: ids))
        #expect(dropped.isEmpty)
        #expect(plan.action == .trash)
        #expect(plan.origin == .manual)
        let outcome = try #require(await model.execute(plan))
        #expect(outcome.plan.succeededCount == 2)
        #expect(Set(mutator.trashed) == ["报告 (1).pdf", "空.txt"])
        #expect(dir.exists("报告.pdf"))
        #expect(!dir.exists("报告 (1).pdf"))
        // 记录里有这两次「移到废纸篓」，可以从记录恢复。
        #expect(model.records.filter { $0.action == .trash && $0.status == .succeeded }.count == 2)
    }

    @Test("换目录、移除授权之后，「已移到废纸篓、还没清空」仍然算上旧目录移走的文件")
    func pendingTrashKeepsRecordsFromPreviousGrants() async throws {
        let first = try TestDirectory(); defer { first.cleanup() }
        let second = try TestDirectory(); defer { second.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(first, "报告.pdf", "same bytes")
        try write(first, "报告 (1).pdf", "same bytes")

        let (model, _) = await makeModel(first, trash: trash)
        await model.scanForCleanup()
        let confirmation = try model.prepareCleanup(ids: ["报告 (1).pdf"])
        let (plan, _) = try await model.makeCleanupPlan(confirmation)
        _ = await model.execute(plan)
        await model.waitUntilIdle()
        let trashed = try #require(model.records.first { $0.action == .trash })
        let size = trashed.versionBefore.size
        #expect(size > 0)

        // 概览按清理记录里废纸篓的绝对位置估算：换成假废纸篓目录，核对那个位置还在。
        let home = try TestDirectory(); defer { home.cleanup() }
        let dev = DevCleanupModel(
            access: FakeHomeAccess(home: home.root),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: trash.url("dev.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false }
        )
        let overview = CleanupOverviewModel(
            dev: dev,
            scanDownloads: { _ in },
            downloadRecords: { model.trashEstimateRecords },
            homeTrash: trash.root,
            store: SpaceBreakdownStore(url: trash.url("space.json")),
            defaults: UserDefaults(suiteName: "TidyMacTests.pending-grants.\(UUID().uuidString)")!,
            readCapacity: { nil },
            isSystemBusy: { false }
        )

        overview.refreshPendingTrash()
        #expect(overview.pendingTrash == TrashEstimate(size: size, count: 1, isEstimate: false))

        // 换成另一个目录：历史里不再显示旧目录的记录，但废纸篓里的文件还在占空间。
        await model.authorize(url: second.root)
        #expect(model.records.isEmpty, "历史只看当前目录")
        overview.refreshPendingTrash()
        #expect(overview.pendingTrash == TrashEstimate(size: size, count: 1, isEstimate: false),
                "换目录后不能把旧目录移进废纸篓的文件从估算里丢掉")

        // 移除授权：记录仍然算数。
        await model.removeGrant()
        #expect(model.grant == nil)
        overview.refreshPendingTrash()
        #expect(overview.pendingTrash == TrashEstimate(size: size, count: 1, isEstimate: false),
                "移除授权后文件还在废纸篓里，数字不能消失")
    }

    @Test("副本和原件同时选中：确认框的数量、大小只算会移动的原件，并带出留下的副本数")
    func confirmationCountsOnlyWhatWillMove() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "Foo.dmg", "installer bytes", daysAgo: 3)
        try write(dir, "Foo (1).dmg", "installer bytes", daysAgo: 3)
        let scan: CleanupScanRun = { root, grantID, snapshot, now, isCancelled in
            CleanupService.scan(root: root, grantID: grantID, snapshot: snapshot, now: now,
                                installedAppNames: ["Foo"], isCancelled: isCancelled)
        }
        let (model, mutator) = await makeModel(dir, trash: trash, cleanupScan: scan)
        await model.scanForCleanup()
        let ids: Set<String> = ["Foo.dmg", "Foo (1).dmg"]
        #expect(Set(model.cleanupReport.candidates.map(\.id)).isSuperset(of: ids))

        let confirmation = try model.prepareCleanup(ids: ids)
        let size = Int64("installer bytes".utf8.count)
        #expect(confirmation.count == 1)
        #expect(confirmation.size == size, "两份都选中也只有原件会移动，大小不能翻倍")
        #expect(confirmation.pairedCopyCount == 1)

        // 页脚和确认框用同一套算法。
        let summary = model.cleanupReport.moveSummary(of: ids)
        #expect(summary == confirmation.summary)
        #expect(summary.movingCount == 1 && summary.movingSize == size && summary.pairedCopyCount == 1)

        // 实际移动的正是确认框说的那一个。
        let (plan, dropped) = try await model.makeCleanupPlan(confirmation)
        #expect(plan.items.count == confirmation.count)
        #expect(dropped.map(\.relativePath) == ["Foo (1).dmg"])
        _ = await model.execute(plan)
        #expect(mutator.trashed == ["Foo.dmg"])
        #expect(dir.exists("Foo (1).dmg"))
    }

    @Test("只选副本、或副本的原件不在批里：没有被留下的副本，数量照实算")
    func confirmationWithoutPairedCopies() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "Foo.dmg", "installer bytes", daysAgo: 3)
        try write(dir, "Foo (1).dmg", "installer bytes", daysAgo: 3)
        let scan: CleanupScanRun = { root, grantID, snapshot, now, isCancelled in
            CleanupService.scan(root: root, grantID: grantID, snapshot: snapshot, now: now,
                                installedAppNames: ["Foo"], isCancelled: isCancelled)
        }
        let (model, _) = await makeModel(dir, trash: trash, cleanupScan: scan)
        await model.scanForCleanup()
        let copyOnly = try model.prepareCleanup(ids: ["Foo (1).dmg"])
        #expect(copyOnly.count == 1 && copyOnly.pairedCopyCount == 0)
        #expect(copyOnly.size == Int64("installer bytes".utf8.count))
    }

    @Test("扫描之后被改过的文件不移动")
    func changedAfterScanIsDropped() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.txt", "", daysAgo: 3)
        try write(dir, "b.txt", "", daysAgo: 3)
        let (model, mutator) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()

        try write(dir, "a.txt", "now has content", daysAgo: 3)   // 改了内容
        let (plan, dropped) = try await model.makeCleanupPlan(model.prepareCleanup(ids: ["a.txt", "b.txt"]))
        #expect(dropped.map(\.relativePath) == ["a.txt"])
        #expect(plan.items.map(\.sourceRelativePath) == ["b.txt"])
        _ = await model.execute(plan)
        #expect(mutator.trashed == ["b.txt"])
        #expect(dir.exists("a.txt"))
    }

    @Test("「保留的那份」不在了或内容变了，副本就不再删")
    func duplicateWithoutKeeperIsDropped() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "照片.jpg", "pixels")
        try write(dir, "照片 (1).jpg", "pixels")
        let (model, _) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupReport.preselectedIDs == ["照片 (1).jpg"])

        try FileManager.default.removeItem(at: dir.root.appendingPathComponent("照片.jpg"))
        await #expect(throws: AppModel.CleanupPlanError.nothingLeftAfterVerification) {
            try await model.makeCleanupPlan(model.prepareCleanup(ids: ["照片 (1).jpg"]))
        }
        #expect(dir.exists("照片 (1).jpg"), "唯一剩下的那份绝不能被删")
    }

    @Test("「保留的那份」大小不变但内容变了：副本不进计划，假废纸篓里什么都没有")
    func duplicateWithSameSizeDifferentKeeperBytesIsNeverTrashed() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "照片.jpg", "pixels")
        try write(dir, "照片 (1).jpg", "pixels")
        let (model, mutator) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupReport.preselectedIDs == ["照片 (1).jpg"])
        let confirmation = try model.prepareCleanup(ids: ["照片 (1).jpg"])

        let keeperURL = dir.root.appendingPathComponent("照片.jpg")
        let oldDate = try #require(try FileManager.default.attributesOfItem(atPath: keeperURL.path)[.modificationDate] as? Date)
        try Data("PIXELS".utf8).write(to: keeperURL)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: keeperURL.path)

        await #expect(throws: AppModel.CleanupPlanError.nothingLeftAfterVerification) {
            try await model.makeCleanupPlan(confirmation)
        }
        #expect(mutator.trashed.isEmpty)
        #expect(dir.exists("照片 (1).jpg") && dir.exists("照片.jpg"))
    }

    @Test("压缩包旁边已解压的文件夹少了文件：压缩包不进计划，也不会被移走")
    func zipWithBrokenExtractedFolderIsNeverTrashed() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try Data(TestZip.make([("资料/a.txt", Array("alpha".utf8)), ("资料/b.txt", Array("beta!".utf8))]))
            .write(to: dir.root.appendingPathComponent("资料.zip"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
                                              ofItemAtPath: dir.root.appendingPathComponent("资料.zip").path)
        try FileManager.default.createDirectory(at: dir.root.appendingPathComponent("资料"), withIntermediateDirectories: false)
        try write(dir, "资料/a.txt", "alpha")
        try write(dir, "资料/b.txt", "beta!")
        let (model, mutator) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupReport.preselectedIDs == ["资料.zip"])
        let confirmation = try model.prepareCleanup(ids: ["资料.zip"])

        try FileManager.default.removeItem(at: dir.root.appendingPathComponent("资料/b.txt"))
        await #expect(throws: AppModel.CleanupPlanError.nothingLeftAfterVerification) {
            try await model.makeCleanupPlan(confirmation)
        }
        #expect(mutator.trashed.isEmpty)
        #expect(dir.exists("资料.zip"), "压缩包可能是唯一的一份")
    }

    @Test("重新扫描替换了同名候选，旧确认不能清理新文件")
    func confirmationRejectsReplacement() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.txt", "")
        let (model, mutator) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        let confirmation = try model.prepareCleanup(ids: ["a.txt"])

        try FileManager.default.removeItem(at: dir.root.appendingPathComponent("a.txt"))
        try write(dir, "a.txt", "", daysAgo: 15)
        await model.scanForCleanup()
        #expect(model.cleanupReport.preselectedIDs == ["a.txt"])
        await #expect(throws: AppModel.CleanupPlanError.unavailable) {
            try await model.makeCleanupPlan(confirmation)
        }
        #expect(dir.exists("a.txt"))
        #expect(mutator.trashed.isEmpty)
    }

    @Test("更换目录后立即清除旧候选，旧确认不能用于新目录")
    func confirmationRejectsNewDirectory() async throws {
        let first = try TestDirectory(); defer { first.cleanup() }
        let second = try TestDirectory(); defer { second.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(first, "a.txt", "")
        try write(second, "a.txt", "")
        let (model, mutator) = await makeModel(first, trash: trash)
        await model.scanForCleanup()
        let confirmation = try model.prepareCleanup(ids: ["a.txt"])

        await model.authorize(url: second.root)
        #expect(model.cleanupReport.candidates.isEmpty)
        await model.scanForCleanup()
        #expect(model.cleanupReport.preselectedIDs == ["a.txt"])
        await #expect(throws: AppModel.CleanupPlanError.unavailable) {
            try await model.makeCleanupPlan(confirmation)
        }
        #expect(second.exists("a.txt"))
        #expect(mutator.trashed.isEmpty)
    }

    @Test("用户选了「这次保留」的文件不会出现在清理列表里")
    func keptFilesAreNotOffered() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "留着.dmg", "installer bytes", daysAgo: 3)
        let (model, _) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupReport.candidates.map(\.relativePath) == ["留着.dmg"], "保留之前会列出")
        let item = try #require(model.reviewItems.first { $0.file.displayName == "留着.dmg" })
        await model.applyDecision(.keep, to: item)
        await model.scanForCleanup()
        #expect(model.cleanupReport.candidates.isEmpty)
    }

    @Test("没勾选或勾选了不存在的条目：不生成计划")
    func invalidSelectionsAreRejected() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let (model, _) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        await #expect(throws: AppModel.CleanupPlanError.nothingSelected) { try await model.makeCleanupPlan(model.prepareCleanup(ids: [])) }
        await #expect(throws: AppModel.CleanupPlanError.unavailable) { try await model.makeCleanupPlan(model.prepareCleanup(ids: ["不存在.txt"])) }
    }

    @Test("面板提示：超过 30 分钟才重新检查；暂停时不检查")
    func summaryRefreshIsThrottled() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.pdf", "same")
        try write(dir, "a (1).pdf", "same")
        let (model, _) = await makeModel(dir, trash: trash)

        await model.refreshCleanupSummaryIfStale()
        #expect(model.cleanupSummary?.count == 1)
        try write(dir, "b.txt", "", daysAgo: 3)   // 新出现一个空文件
        await model.refreshCleanupSummaryIfStale()
        #expect(model.cleanupSummary?.count == 1, "30 分钟内不重复检查")
        await model.refreshCleanupSummaryIfStale(maxAge: 0)
        #expect(model.cleanupSummary?.count == 2)

        await model.setPaused(true)
        try write(dir, "c.txt", "", daysAgo: 3)
        await model.refreshCleanupSummaryIfStale(maxAge: 0)
        #expect(model.cleanupSummary?.count == 2, "暂停时不检查")
    }

    @Test("面板加上清理提示后仍在 520 pt 以内")
    func panelWithHintFits() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.pdf", "same")
        try write(dir, "a (1).pdf", "same")
        let (model, _) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupSummary != nil)
        let size = NSHostingController(rootView: MenuBarPanel().environment(model)).sizeThatFits(in: CGSize(width: 360, height: 500))
        #expect(size.width <= 361)
        #expect(size.height <= 520)
    }

    @Test("开发者空间的文案不再声称只移到废纸篓：确认框有直接删除，文案要说明不能恢复")
    func developerCopyDisclosesPermanentDelete() {
        let page = CleanupWindow.subtitle(for: .developer)
        #expect(page.contains("直接删除"))
        #expect(page.contains("不能恢复"))
        #expect(!page.hasSuffix("只移到废纸篓。"))
        let help = MenuBarPanel.devSafeHelp
        #expect(help.contains("直接删除"))
        #expect(help.contains("不能恢复"))
        // 下载目录页确实只移到废纸篓，文案保持原样。
        #expect(CleanupWindow.subtitle(for: .downloads).contains("只移到废纸篓"))
    }

    // MARK: 下载目录清理页：失败时不能显示「已经干净」

    @Test("检查没能打开目录：页面状态是「没能检查」，不是「没有需要清理的文件」")
    func scanFailureIsNotShownAsClean() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.txt", "", daysAgo: 3)
        let access = SwitchableDirectoryAccess()
        let (model, _) = await makeModel(dir, trash: trash, access: access)
        await model.scanForCleanup()
        #expect(model.cleanupPageState == .hasCandidates)

        access.isFailing = true
        await model.scanForCleanup()
        #expect(model.grant?.status == .active)
        #expect(model.cleanupReport.candidates.isEmpty)
        #expect(model.cleanupScanFailed)
        #expect(model.cleanupPageState == .scanFailed)

        // 目录恢复后重新检查：回到正常状态。
        access.isFailing = false
        await model.scanForCleanup()
        #expect(!model.cleanupScanFailed)
        #expect(model.cleanupPageState == .hasCandidates)
    }

    @Test("目录真的没有可清理的文件时，才是「已经干净」")
    func cleanDirectoryIsClean() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "笔记.txt", "内容", daysAgo: 3)
        let (model, _) = await makeModel(dir, trash: trash)
        await model.scanForCleanup()
        #expect(model.cleanupPageState == .clean)
    }

    @Test("授权失效：页面状态是「授权已失效」，prepareCleanup 抛 unavailable")
    func inactiveGrantIsNotShownAsClean() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.txt", "", daysAgo: 3)
        let access = SwitchableDirectoryAccess()
        let (model, _) = await makeModel(dir, trash: trash, access: access)
        await model.scanForCleanup()
        #expect(model.cleanupReport.candidates.count == 1)

        // 扫描时打不开目录 → 授权被标记为失效，旧候选随之清空。
        access.isFailing = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.grant?.status != .active)
        #expect(model.cleanupPageState == .grantUnavailable)
        #expect(model.cleanupReport.candidates.isEmpty)
        #expect(throws: AppModel.CleanupPlanError.unavailable) {
            try model.prepareCleanup(ids: ["a.txt"])
        }
        #expect(dir.exists("a.txt"))
    }

    @Test("授权失效后重新授权：还没检查过，不能显示「没有需要清理的文件」")
    func reauthorizedGrantIsNotShownAsCleanBeforeScan() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(dir, "a.txt", "", daysAgo: 3)
        let access = SwitchableDirectoryAccess()
        let (model, _) = await makeModel(dir, trash: trash, access: access)
        // 刚授权、还没检查过。
        #expect(model.cleanupReport.scannedAt == .distantPast)
        #expect(model.cleanupPageState == .notScanned)
        let firstKey = model.cleanupScopeKey

        await model.scanForCleanup()
        #expect(model.cleanupPageState == .hasCandidates)

        access.isFailing = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.cleanupPageState == .grantUnavailable)
        let staleKey = model.cleanupScopeKey
        #expect(staleKey != firstKey)

        // 用户重新授权：授权恢复可用，但这个目录还没检查过。
        access.isFailing = false
        await model.authorize(url: dir.root)
        #expect(model.grant?.status == .active)
        #expect(model.cleanupScopeKey != staleKey)
        #expect(model.cleanupPageState == .notScanned)

        // 检查之后才有结论。
        await model.scanForCleanup()
        #expect(model.cleanupPageState == .hasCandidates)
    }

    @Test("检查过、确实没有可清理的文件：授权改动后重新检查才回到「已经干净」")
    func emptyDirectoryBecomesCleanOnlyAfterScan() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let (model, _) = await makeModel(dir, trash: trash)
        #expect(model.cleanupPageState == .notScanned)
        await model.scanForCleanup()
        #expect(model.cleanupPageState == .clean)
    }

    @Test("存储不可用：prepareCleanup 抛 unavailable，页面可以据此提示")
    func storageIssueBlocksPrepare() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            storageIssue: "状态文件无法读取", automaticallyBootstrap: false
        )
        await model.bootstrap()
        await model.authorize(url: dir.root)
        #expect(model.storageIssue != nil)
        #expect(throws: AppModel.CleanupPlanError.unavailable) {
            try model.prepareCleanup(ids: ["a.txt"])
        }
    }

    @Test("菜单栏面板自动刷新：用 utility 优先级运行，系统忙时跳过")
    func menuBarRefreshUsesUtilityPriorityAndSkipsWhenBusy() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let priorities = PriorityLog()
        let busy = StopFlag()
        let scan: CleanupScanRun = { _, _, _, now, _ in
            priorities.add(Task.currentPriority)
            return CleanupReport(candidates: [], scannedAt: now)
        }
        let (model, _) = await makeModel(dir, trash: trash, cleanupScan: scan, isSystemBusy: { busy.isSet })

        // 系统忙时跳过。
        busy.set()
        await Task(priority: .userInitiated) { @MainActor in
            await model.refreshCleanupSummaryIfStale()
        }.value
        #expect(priorities.values.isEmpty)

        // 不忙时以 .utility 或更低优先级运行，不会被主线程调用方提级。
        busy.reset()
        await Task(priority: .userInitiated) { @MainActor in
            await model.refreshCleanupSummaryIfStale()
        }.value
        #expect(priorities.values.count == 1)
        #expect(priorities.values[0].rawValue <= TaskPriority.utility.rawValue, "\(priorities.values)")
    }

    @Test("下载目录清理结果文案带大小并提示清空废纸篓后腾出空间")
    func downloadsTrashResultIncludesSizeAndEmptyTrashHint() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let version = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 2_048, modifiedAt: now, statusChangedAt: now)
        let okItem = OperationItem(fileID: UUID(), sourceRelativePath: "a.dmg", targetRelativePath: nil,
                                   expectedVersion: version, status: .succeeded)
        let skippedItem = OperationItem(fileID: UUID(), sourceRelativePath: "b.dmg", targetRelativePath: nil,
                                        expectedVersion: version, status: .skipped)
        let plan = OperationPlan(grantID: UUID(), action: .trash, targetCategoryID: nil,
                                 items: [okItem, skippedItem], createdAt: now)
        let outcome = ExecutionOutcome(plan: plan, abortedByLoggingFailure: false, stoppedByUser: false)
        let text = CleanupWindow.trashResultText(for: outcome)
        #expect(text?.contains(FileInspection.formatBytes(2_048)) == true)
        #expect(text?.contains("清空废纸篓后腾出空间") == true)
        #expect(text?.contains("1 项被跳过或失败") == true)

        let aborted = ExecutionOutcome(plan: plan, abortedByLoggingFailure: true, stoppedByUser: false)
        #expect(CleanupWindow.trashResultText(for: aborted) == nil)

        let archivePlan = OperationPlan(grantID: UUID(), action: .archive, targetCategoryID: nil,
                                        items: [okItem], createdAt: now)
        #expect(CleanupWindow.trashResultText(for: ExecutionOutcome(plan: archivePlan, abortedByLoggingFailure: false, stoppedByUser: false)) == nil)
    }

    @Test("下载目录清理底部栏：无授权禁用重新检查，核对或移动中禁用全部按钮")
    func cleanupActionBarDisabledStates() {
        let noGrant = CleanupWindow.actionBarButtonsDisabled(
            grantStatus: nil, isScanning: false, isCleaning: false, isExecuting: false,
            hasSelection: false, hasPreselected: false, hasStorageIssue: false
        )
        #expect(noGrant.rescan)

        let idle = CleanupWindow.actionBarButtonsDisabled(
            grantStatus: .active, isScanning: false, isCleaning: false, isExecuting: false,
            hasSelection: true, hasPreselected: true, hasStorageIssue: false
        )
        #expect(!idle.selectSuggested && !idle.rescan && !idle.trash)

        let verifying = CleanupWindow.actionBarButtonsDisabled(
            grantStatus: .active, isScanning: false, isCleaning: true, isExecuting: false,
            hasSelection: true, hasPreselected: true, hasStorageIssue: false
        )
        #expect(verifying.selectSuggested && verifying.rescan && verifying.trash)

        let executing = CleanupWindow.actionBarButtonsDisabled(
            grantStatus: .active, isScanning: false, isCleaning: false, isExecuting: true,
            hasSelection: true, hasPreselected: true, hasStorageIssue: false
        )
        #expect(executing.selectSuggested && executing.rescan && executing.trash)
    }
}
