import Foundation
import Testing
@testable import TidyMac

/// 菜单栏「最近整理」的过滤与截断规则。
///
/// 这些规则容易在改动中悄悄走偏（例如把失败项也列进去），
/// 而界面里又不容易一眼看出来，因此单独固定成用例。
@Suite("菜单栏最近整理")
struct MenuBarActivityTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeRecord(
        name: String,
        kind: FileKind?,
        status: ItemStatus = .succeeded,
        action: OperationAction = .archive,
        at offset: TimeInterval = 0
    ) -> OperationRecord {
        OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: UUID(),
            action: action,
            originalRelativePath: name,
            originalDisplayName: name,
            resultingRelativePath: kind.map { "\($0.directoryName)/\(name)" },
            resultingTrashPath: nil,
            versionBefore: FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: 1),
                size: 1,
                modifiedAt: now,
                statusChangedAt: now
            ),
            versionAfter: nil,
            categoryID: kind?.categoryID,
            status: status,
            issue: nil,
            recordedAt: now.addingTimeInterval(offset)
        )
    }

    @Test("按顺序给出文件名与去向目录")
    func mapsNameAndDestination() {
        let rows = MenuBarActivity.recent(from: [
            makeRecord(name: "签证材料.pdf", kind: .safeBox, at: 3),
            makeRecord(name: "报告.pdf", kind: .documents, at: 2),
            makeRecord(name: "截图.png", kind: .images, at: 1),
        ])

        #expect(rows.count == 3)
        #expect(rows[0].displayName == "签证材料.pdf")
        #expect(rows[0].destinationName == "安全箱")
        #expect(rows[0].systemImage == FileKind.safeBox.systemImage)
        #expect(rows[1].destinationName == "文档")
        #expect(rows[2].destinationName == "图片")
        #expect(rows[0].relativePath == "安全箱/签证材料.pdf")
    }

    @Test("失败与跳过的记录不进入最近整理")
    func hidesUnsuccessfulRecords() {
        let rows = MenuBarActivity.recent(from: [
            makeRecord(name: "重名.pdf", kind: .documents, status: .skipped),
            makeRecord(name: "坏文件.pdf", kind: .documents, status: .failed),
            makeRecord(name: "待核对.pdf", kind: .documents, status: .needsReconciliation),
            makeRecord(name: "正常.pdf", kind: .documents),
        ])

        #expect(rows.count == 1)
        #expect(rows[0].displayName == "正常.pdf")
    }

    @Test("移到废纸篓与恢复不属于整理到文件夹")
    func ignoresNonArchiveActions() {
        let rows = MenuBarActivity.recent(from: [
            makeRecord(name: "旧.zip", kind: nil, action: .trash),
            makeRecord(name: "回来.pdf", kind: .documents, action: .restore),
            makeRecord(name: "资料.zip", kind: .archives),
        ])

        #expect(rows.count == 1)
        #expect(rows[0].displayName == "资料.zip")
        #expect(rows[0].destinationName == "压缩包")
    }

    @Test("最多只给 5 条")
    func capsAtFive() {
        let records = (1...9).map { index in
            makeRecord(name: "file-\(index).pdf", kind: .documents, at: TimeInterval(-index))
        }
        let rows = MenuBarActivity.recent(from: records)

        #expect(rows.count == MenuBarActivity.limit)
        #expect(rows.count == 5)
        #expect(rows.map(\.displayName) == (1...5).map { "file-\($0).pdf" })
    }

    @Test("没有记录时为空，由界面显示占位文案")
    func emptyWhenNoRecords() {
        #expect(MenuBarActivity.recent(from: []).isEmpty)
    }

    @Test("之后被恢复放回原位的文件不再算作「最近整理」")
    func hidesArchiveRecordsThatWereRestored() {
        let restoredArchiveID = UUID()
        let archive = makeRecord(name: "report.pdf", kind: .documents, at: 3)
        let restoredArchive = OperationRecord(
            id: restoredArchiveID,
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: UUID(),
            action: .archive,
            originalRelativePath: "报告.pdf",
            originalDisplayName: "报告.pdf",
            resultingRelativePath: "文档/报告.pdf",
            resultingTrashPath: nil,
            versionBefore: archive.versionBefore,
            versionAfter: nil,
            categoryID: FileKind.documents.categoryID,
            status: .succeeded,
            issue: nil,
            recordedAt: now.addingTimeInterval(2)
        )
        // 恢复成功后，原归档记录仍然存在（恢复只是追加一条记录）。
        let restore = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: UUID(),
            action: .restore,
            originalRelativePath: "文档/报告.pdf",
            originalDisplayName: "报告.pdf",
            resultingRelativePath: "报告.pdf",
            resultingTrashPath: nil,
            versionBefore: archive.versionBefore,
            versionAfter: nil,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: now.addingTimeInterval(1),
            restoresRecordID: restoredArchiveID
        )
        // 恢复失败（例如原位置已有同名文件）不能把归档行也一起藏起来：文件还在分类文件夹里。
        let failedRestore = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: UUID(),
            action: .restore,
            originalRelativePath: "文档/旧.pdf",
            originalDisplayName: "旧.pdf",
            resultingRelativePath: nil,
            resultingTrashPath: nil,
            versionBefore: archive.versionBefore,
            versionAfter: nil,
            categoryID: nil,
            status: .skipped,
            issue: nil,
            recordedAt: now,
            restoresRecordID: archive.id
        )

        let rows = MenuBarActivity.recent(from: [restore, restoredArchive, failedRestore, archive])
        #expect(rows.map(\.displayName) == ["report.pdf"])
        #expect(rows.first?.destinationName == "文档")
    }

    @Test("最近整理先排除已恢复的条目，再截断到 5 条")
    func restoredEntriesAreExcludedBeforeTheLimit() {
        let archives = (1...6).map { index in
            makeRecord(name: "file-\(index).pdf", kind: .documents, at: TimeInterval(-index))
        }
        // 最新的那条已被恢复：不能占掉 5 条里的一个位置，让更早的一条被截掉。
        let newest = archives[0]
        let restore = OperationRecord(
            planID: UUID(),
            itemID: UUID(),
            fileID: UUID(),
            grantID: UUID(),
            action: .restore,
            originalRelativePath: newest.originalRelativePath,
            originalDisplayName: newest.originalDisplayName,
            resultingRelativePath: newest.originalRelativePath,
            resultingTrashPath: nil,
            versionBefore: newest.versionBefore,
            versionAfter: nil,
            categoryID: nil,
            status: .succeeded,
            issue: nil,
            recordedAt: now,
            restoresRecordID: newest.id
        )

        let rows = MenuBarActivity.recent(from: [restore] + archives)
        #expect(rows.count == 5)
        #expect(rows.map(\.displayName) == (2...6).map { "file-\($0).pdf" })
    }

    @Test("类别无法解析时用路径里的目录名兜底")
    func fallsBackToPathDirectory() {
        var record = makeRecord(name: "未知.pdf", kind: nil)
        record = OperationRecord(
            planID: record.planID,
            itemID: record.itemID,
            fileID: record.fileID,
            grantID: record.grantID,
            action: .archive,
            originalRelativePath: "未知.pdf",
            originalDisplayName: "未知.pdf",
            resultingRelativePath: "已归档/票据/未知.pdf",
            resultingTrashPath: nil,
            versionBefore: record.versionBefore,
            versionAfter: nil,
            categoryID: "receipts",
            status: .succeeded,
            issue: nil,
            recordedAt: now
        )

        let row = MenuBarActivity.row(from: record)
        #expect(row.destinationName == "票据")
        #expect(row.systemImage == "folder")
    }

    @Test("同一天显示时分，跨天显示月日")
    func compactTimeFormat() {
        let sameDay = now.addingTimeInterval(-3600)
        #expect(MenuBarActivity.compactTimeText(sameDay, now: now).count == 5)
        #expect(MenuBarActivity.compactTimeText(sameDay, now: now).contains(":"))

        let otherDay = now.addingTimeInterval(-3 * 86_400)
        #expect(MenuBarActivity.compactTimeText(otherDay, now: now).contains("月"))
    }

    @Test("菜单栏状态图标覆盖未授权、失效、待核对、暂停、整理中、自动中与仅手动")
    func menuBarIconStateResolvesAllStates() {
        let activeGrant = DirectoryGrant(
            bookmark: Data(),
            displayPath: "/tmp/Downloads",
            createdAt: now,
            status: .active
        )
        let staleGrant = DirectoryGrant(
            bookmark: Data(),
            displayPath: "/tmp/Downloads",
            createdAt: now,
            status: .stale
        )

        #expect(MenuBarIconState.resolve(
            grant: nil, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: false, isScanning: false, isExecuting: false, isAutoSortActive: false
        ) == .needsAttention(badgeText: "未选目录"))

        #expect(MenuBarIconState.resolve(
            grant: staleGrant, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: false, isScanning: false, isExecuting: false, isAutoSortActive: true
        ) == .needsAttention(badgeText: "需重新授权"))

        #expect(MenuBarIconState.resolve(
            grant: activeGrant, storageIssue: nil, pendingReconciliationCount: 2,
            isPaused: false, isScanning: false, isExecuting: false, isAutoSortActive: true
        ) == .needsAttention(badgeText: "待核对"))

        #expect(MenuBarIconState.resolve(
            grant: activeGrant, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: true, isScanning: false, isExecuting: false, isAutoSortActive: true
        ) == .paused)

        #expect(MenuBarIconState.resolve(
            grant: activeGrant, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: false, isScanning: true, isExecuting: false, isAutoSortActive: true
        ) == .busy)

        #expect(MenuBarIconState.resolve(
            grant: activeGrant, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: false, isScanning: false, isExecuting: false, isAutoSortActive: true
        ) == .autoSorting)

        #expect(MenuBarIconState.resolve(
            grant: activeGrant, storageIssue: nil, pendingReconciliationCount: 0,
            isPaused: false, isScanning: false, isExecuting: false, isAutoSortActive: false
        ) == .manualOnly)
    }

    @Test("整理窗口排序方式：大小降序、发现时间降序、名称升序及文件夹排序")
    func reviewSortOrderSortsFilesAndFolders() {
        let makeItem: (String, Int64, TimeInterval) -> ReviewItem = { name, bytes, age in
            let date = now.addingTimeInterval(age)
            let version = FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: UInt64(abs(name.hashValue))),
                size: bytes,
                modifiedAt: date,
                statusChangedAt: date
            )
            let file = FileRecord(
                id: UUID(),
                grantID: UUID(),
                relativePath: name,
                displayName: name,
                version: version,
                contentTypeIdentifier: nil,
                byteCount: bytes,
                firstSeenAt: date,
                lastSeenAt: date,
                archivedRelativePath: nil,
                isPresentAtSource: true
            )
            let suggestion = Suggestion(
                fileID: file.id,
                fileVersion: version,
                kind: .needsReview,
                source: .rule,
                rationale: "测试",
                createdAt: date
            )
            return ReviewItem(file: file, suggestion: suggestion, isSelected: false, overriddenCategoryID: nil, suppression: nil)
        }

        let smallNew = makeItem("beta.pdf", 100, 100)
        let largeOld = makeItem("alpha.pdf", 5_000, -100)
        let mediumMid = makeItem("gamma.pdf", 1_000, 0)
        let items = [smallNew, largeOld, mediumMid]

        #expect(ReviewSortOrder.sort(items, by: .sizeDescending).map(\.file.displayName) == ["alpha.pdf", "gamma.pdf", "beta.pdf"])
        #expect(ReviewSortOrder.sort(items, by: .newestFirst).map(\.file.displayName) == ["beta.pdf", "gamma.pdf", "alpha.pdf"])
        #expect(ReviewSortOrder.sort(items, by: .nameAscending).map(\.file.displayName) == ["alpha.pdf", "beta.pdf", "gamma.pdf"])

        let folderA = TopLevelFolder(
            id: "A", relativePath: "A", displayName: "A",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 10), size: 0, modifiedAt: now.addingTimeInterval(-50), statusChangedAt: now),
            directItemCount: 2, sampleChildren: [], isCompanionWebFolder: false
        )
        let folderB = TopLevelFolder(
            id: "B", relativePath: "B", displayName: "B",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 11), size: 0, modifiedAt: now.addingTimeInterval(50), statusChangedAt: now),
            directItemCount: 8, sampleChildren: [], isCompanionWebFolder: false
        )
        #expect(ReviewSortOrder.sortFolders([folderA, folderB], by: .sizeDescending).map(\.displayName) == ["B", "A"])
        #expect(ReviewSortOrder.sortFolders([folderA, folderB], by: .newestFirst).map(\.displayName) == ["B", "A"])
        #expect(ReviewSortOrder.sortFolders([folderB, folderA], by: .nameAscending).map(\.displayName) == ["A", "B"])
    }

    @Test("文件类型展示过滤动态 UTI（dyn.*）并给出可读扩展名描述")
    func fileTypeDisplayHidesDynamicUTI() {
        let dynRecord = FileRecord(
            id: UUID(),
            grantID: UUID(),
            relativePath: "notes.xyz123",
            displayName: "notes.xyz123",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 12, modifiedAt: now, statusChangedAt: now),
            contentTypeIdentifier: "dyn.ah62d4rv4ge81u8p4ge3dg",
            byteCount: 12,
            firstSeenAt: now,
            lastSeenAt: now,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
        let desc = FileTypeDisplay.description(for: dynRecord)
        #expect(!desc.contains("dyn."))
        #expect(desc == ".XYZ123 文件")

        let noExt = FileRecord(
            id: UUID(),
            grantID: UUID(),
            relativePath: "README",
            displayName: "README",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 2), size: 12, modifiedAt: now, statusChangedAt: now),
            contentTypeIdentifier: nil,
            byteCount: 12,
            firstSeenAt: now,
            lastSeenAt: now,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
        #expect(FileTypeDisplay.description(for: noExt) == "普通文件")
    }

    @Test("历史记录筛选与定位：覆盖自动整理、手动、废纸篓与可恢复")
    func historyFilterAndRevealResolveArchiveURL() throws {
        let directory = try TestDirectory(name: "history-reveal-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/auto.pdf", contents: "ok")
        let version = try FileInspection.version(at: directory.url("文档/auto.pdf"))
        let autoRecord = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(),
            grantID: UUID(), action: .archive, originalRelativePath: "auto.pdf",
            originalDisplayName: "auto.pdf", resultingRelativePath: "文档/auto.pdf",
            resultingTrashPath: nil, versionBefore: version,
            versionAfter: nil, categoryID: "documents", status: .succeeded, issue: nil,
            recordedAt: now, origin: .autoSort
        )
        let manualRecord = makeRecord(name: "manual.png", kind: .images)
        let trashRecord = makeRecord(name: "old.dmg", kind: nil, action: .trash)
        let restorableIDs: Set<UUID> = [manualRecord.id]

        #expect(HistoryFilter.matches(record: autoRecord, filter: .autoSort, restorableIDs: restorableIDs))
        #expect(!HistoryFilter.matches(record: manualRecord, filter: .autoSort, restorableIDs: restorableIDs))
        #expect(HistoryFilter.matches(record: manualRecord, filter: .manual, restorableIDs: restorableIDs))
        #expect(HistoryFilter.matches(record: trashRecord, filter: .trash, restorableIDs: restorableIDs))
        #expect(HistoryFilter.matches(record: manualRecord, filter: .restorable, restorableIDs: restorableIDs))
        #expect(!HistoryFilter.matches(record: autoRecord, filter: .restorable, restorableIDs: restorableIDs))

        let exact = HistoryReveal.resolveArchiveURL(for: autoRecord, under: directory.root)
        #expect(exact.exactMatch)
        #expect(exact.url.lastPathComponent == "auto.pdf")

        let item = directory.url("文档/auto.pdf")
        let sibling = try TestDirectory()
        defer { sibling.cleanup() }

        // 同一文件原地编辑后仍可定位。
        let writer = try FileHandle(forWritingTo: item)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(" updated".utf8))
        try writer.close()
        #expect(HistoryReveal.resolveArchiveURL(for: autoRecord, under: directory.root).exactMatch)

        // 同名文件不能冒充原件，废纸篓书签也共用同一项身份检查。
        let movedItem = sibling.url("original.pdf")
        try FileManager.default.moveItem(at: item, to: movedItem)
        try directory.writeFile("文档/auto.pdf", contents: "ok")
        #expect(!HistoryReveal.matchesRecordedItem(at: item, record: autoRecord))
        let fallbackParent = HistoryReveal.resolveArchiveURL(for: autoRecord, under: directory.root)
        #expect(!fallbackParent.exactMatch)
        #expect(fallbackParent.url.lastPathComponent == "文档")

        // 即使符号链接指向原件所在目录，也只打开已授权的根目录。
        let archive = directory.url("文档")
        try FileManager.default.removeItem(at: item)
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.moveItem(at: movedItem, to: sibling.url("auto.pdf"))
        try FileManager.default.createSymbolicLink(at: archive, withDestinationURL: sibling.root)
        let fallbackRoot = HistoryReveal.resolveArchiveURL(for: autoRecord, under: directory.root)
        #expect(!fallbackRoot.exactMatch)
        #expect(fallbackRoot.url == directory.root)
    }
}

/// 授权成功后可以让后续扫描以「非授权类」错误失败（扫描出错，而不是目录进不去）。
final class GenericFailureAccess: DirectoryAccessing, @unchecked Sendable {
    struct Boom: Error {}
    private let lock = NSLock()
    private var failing = false
    var isFailing: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        if isFailing { throw Boom() }
        return try TemporaryDirectoryAccess().beginAccess(grant: grant)
    }
}

/// 菜单栏面板「目录与待办」：目录进不去、记录不可用、扫描失败或被取消时，
/// 空列表只代表「不知道」，绝不能显示成绿色的「暂时没有需要处理的项目」。
@Suite("菜单栏面板状态")
struct MenuBarStatusContentTests {
    private func grant(_ status: GrantStatus) -> DirectoryGrant {
        DirectoryGrant(bookmark: Data(), displayPath: "/tmp/Downloads", createdAt: Date(), status: status)
    }

    private func resolve(
        _ grant: DirectoryGrant?,
        storageIssue: String? = nil,
        issue: AppModel.ScanIssue? = nil,
        reviewable: Int = 0,
        hasCompletedScan: Bool = true,
        isScanning: Bool = false
    ) -> MenuBarStatusContent {
        MenuBarStatusContent.resolve(
            grant: grant,
            storageIssue: storageIssue,
            lastScanIssue: issue,
            reviewable: reviewable,
            hasCompletedScan: hasCompletedScan,
            isScanning: isScanning
        )
    }

    @Test("一切正常且没有项目：才显示「没有需要处理」")
    func cleanOnlyWhenEverythingIsFine() {
        let content = resolve(grant(.active))
        #expect(content.headline == .clean)
        #expect(content.notice == nil)
    }

    @Test("有项目：显示数量，没有提示")
    func hasItems() {
        let content = resolve(grant(.active), reviewable: 7)
        #expect(content.headline == .count(7))
        #expect(content.notice == nil)
    }

    @Test("授权过期或被拒绝：不显示「没有需要处理」，也不显示旧数量")
    func staleOrDeniedGrant() {
        for status in [GrantStatus.stale, .denied] {
            for reviewable in [0, 5] {
                let content = resolve(grant(status), reviewable: reviewable)
                #expect(content.notice == .grantUnavailable)
                #expect(content.headline == .unknown)
            }
        }
    }

    @Test("记录不可用：空列表显示为无法确认，并带原因")
    func storageIssueIsNotClean() {
        let content = resolve(grant(.active), storageIssue: "无法保存整理记录")
        #expect(content.notice == .storageIssue("无法保存整理记录"))
        #expect(content.headline == .unknown)
        #expect(resolve(grant(.active), storageIssue: "x", reviewable: 3).headline == .count(3))
    }

    @Test("扫描失败：空列表显示为无法确认")
    func scanFailureIsNotClean() {
        let content = resolve(grant(.active), issue: .failed)
        #expect(content.notice == .scanFailed)
        #expect(content.headline == .unknown)
        // 已有的项目仍然列出，但同时提示结果可能过时。
        let withItems = resolve(grant(.active), issue: .failed, reviewable: 2)
        #expect(withItems.notice == .scanFailed)
        #expect(withItems.headline == .count(2))
    }

    @Test("扫描被取消：空列表显示为无法确认")
    func cancelledScanIsNotClean() {
        let content = resolve(grant(.active), issue: .cancelled)
        #expect(content.notice == .scanCancelled)
        #expect(content.headline == .unknown)
    }

    @Test("记录不可用优先于扫描问题")
    func storageIssueWinsOverScanIssue() {
        #expect(resolve(grant(.active), storageIssue: "坏了", issue: .failed).notice == .storageIssue("坏了"))
    }

    @Test("没有授权：不给出「没有需要处理」")
    func noGrant() {
        #expect(resolve(nil).headline == .unknown)
    }

    @Test("还没完成过扫描：空列表是「还没查过」，不是「没有问题」")
    func notScannedYetIsNotClean() {
        let content = resolve(grant(.active), hasCompletedScan: false)
        #expect(content.notice == .notScannedYet)
        #expect(content.headline == .unknown)
        // 正在扫描时不说「还没查过」，扫描中另有提示。
        let scanning = resolve(grant(.active), hasCompletedScan: false, isScanning: true)
        #expect(scanning.notice == nil)
        // 已经有条目时不必再提醒「还没查过」：数量本身不是「一切正常」的结论。
        let withItems = resolve(grant(.active), reviewable: 3, hasCompletedScan: false)
        #expect(withItems.notice == nil)
        #expect(withItems.headline == .count(3))
        // 扫描完成过就照常。
        #expect(resolve(grant(.active), hasCompletedScan: true).headline == .clean)
    }

    @Test("扫描失败或记录不可用优先于「还没查过」")
    func strongerNoticesWinOverNotScannedYet() {
        #expect(resolve(grant(.active), issue: .failed, hasCompletedScan: false).notice == .scanFailed)
        #expect(resolve(grant(.active), storageIssue: "坏了", hasCompletedScan: false).notice == .storageIssue("坏了"))
    }
}

/// 扫描没有正常完成时，模型要记下来，菜单栏面板才能据此不报「一切正常」。
@MainActor
@Suite("菜单栏面板：扫描问题记录")
struct MenuBarScanIssueTests {
    private func makeModel(access: any DirectoryAccessing) async -> AppModel {
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let model = AppModel(
            repository: InMemoryRepository(), access: access, thresholds: .default,
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        return model
    }

    @Test("扫描出错：记为失败并在面板上不显示「没有需要处理」；重新扫描成功后清除")
    func failedScanIsRecordedAndClearedByNextScan() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let access = GenericFailureAccess()
        let model = await makeModel(access: access)
        await model.authorize(url: dir.root)
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.lastScanIssue == nil)

        access.isFailing = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.lastScanIssue == .failed)
        #expect(model.banner?.level == .error)
        let content = MenuBarStatusContent.from(model)
        #expect(content.notice == .scanFailed)
        #expect(content.headline == .unknown)

        access.isFailing = false
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.lastScanIssue == nil)
        #expect(MenuBarStatusContent.from(model).headline == .clean)
    }

    @Test("用户取消扫描：记为取消；换授权后清除")
    func cancelledScanIsRecorded() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let other = try TestDirectory(); defer { other.cleanup() }
        let model = await makeModel(access: TemporaryDirectoryAccess())
        await model.authorize(url: dir.root)
        model.startScan()
        if model.isScanning {
            model.cancelScan()
            #expect(model.lastScanIssue == .cancelled)
            #expect(MenuBarStatusContent.from(model).headline == .unknown)
        }
        await model.waitUntilIdle()

        // 没有在扫描时点取消不算。
        let issueBefore = model.lastScanIssue
        model.cancelScan()
        #expect(model.lastScanIssue == issueBefore)

        await model.authorize(url: other.root)
        #expect(model.lastScanIssue == nil)
    }
}

/// 整理窗口的空状态：和菜单栏面板同一条规矩，只有确认无误才显示绿色对勾。
@Suite("整理窗口空状态")
struct ReviewEmptyStateTests {
    private func grant(_ status: GrantStatus) -> DirectoryGrant {
        DirectoryGrant(bookmark: Data(), displayPath: "/tmp/Downloads", createdAt: Date(), status: status)
    }

    private func resolve(
        _ grant: DirectoryGrant?,
        storageIssue: String? = nil,
        issue: AppModel.ScanIssue? = nil,
        hasCompletedScan: Bool = true,
        isScanning: Bool = false
    ) -> ReviewEmptyState {
        ReviewEmptyState.resolve(
            grant: grant,
            storageIssue: storageIssue,
            lastScanIssue: issue,
            hasCompletedScan: hasCompletedScan,
            isScanning: isScanning
        )
    }

    @Test("没有目录：提示先选目录")
    func noGrant() {
        #expect(resolve(nil) == .noGrant)
    }

    @Test("授权过期或被拒绝：不是「没有需要处理」")
    func staleOrDeniedGrant() {
        for status in [GrantStatus.stale, .denied] {
            #expect(resolve(grant(status)) == .grantUnavailable)
            // 即使上一次扫描有别的结果，授权问题优先。
            #expect(resolve(grant(status), issue: .cancelled) == .grantUnavailable)
        }
    }

    @Test("扫描被取消：无法确认")
    func cancelledScan() {
        #expect(resolve(grant(.active), issue: .cancelled) == .unconfirmed(.scanCancelled))
    }

    @Test("扫描失败：无法确认")
    func failedScan() {
        #expect(resolve(grant(.active), issue: .failed) == .unconfirmed(.scanFailed))
    }

    @Test("记录不可用：无法确认")
    func storageIssue() {
        #expect(resolve(grant(.active), storageIssue: "无法保存") == .unconfirmed(.storageIssue("无法保存")))
    }

    @Test("一切正常：才是真正的「没有需要处理」")
    func clean() {
        #expect(resolve(grant(.active)) == .clean)
    }

    @Test("还没完成过扫描：整理窗口也不显示「暂时没有需要处理的项目」")
    func notScannedYetIsNotClean() {
        #expect(resolve(grant(.active), hasCompletedScan: false) == .unconfirmed(.notScannedYet))
        // 扫描进行中不重复提示。
        #expect(resolve(grant(.active), hasCompletedScan: false, isScanning: true) == .clean)
    }

    @Test("只读模式下：空状态不显示「重新检查」，工具栏与快捷键扫描也禁用")
    @MainActor func readOnlyModeDisablesRecheck() async throws {
        #expect(!ReviewEmptyState.unconfirmed(.storageIssue("只读")).showsRecheckButton)
        #expect(!ReviewEmptyState.noGrant.showsRecheckButton)
        #expect(!ReviewEmptyState.grantUnavailable.showsRecheckButton)
        #expect(!ReviewEmptyState.clean.showsRecheckButton)
        #expect(ReviewEmptyState.unconfirmed(.scanFailed).showsRecheckButton)
        #expect(ReviewEmptyState.unconfirmed(.scanCancelled).showsRecheckButton)
        #expect(ReviewEmptyState.unconfirmed(.notScannedYet).showsRecheckButton)

        let directory = try TestDirectory(name: "readonly-scan-btn-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let readOnlyModel = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            storageIssue: "状态文件由新版本写入，只能查看",
            automaticallyBootstrap: false
        )
        await readOnlyModel.authorize(url: directory.root)
        #expect(!readOnlyModel.canStartScan)

        let writableModel = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await writableModel.authorize(url: directory.root)
        #expect(writableModel.canStartScan)
    }

    @Test("菜单栏底部「重新扫描」使用 userInitiated 与 canStartScan，与其余扫描入口一致")
    func menuBarFooterRescanUsesCanStartScanAndUserInitiated() throws {
        let source = try String(
            contentsOf: LocalizationHarnessTests.repoRoot.appendingPathComponent("TidyMac/Features/MenuBar/MenuBarPanel.swift"),
            encoding: .utf8
        )
        let footerStart = try #require(source.range(of: "private var footer: some View"))
        let footerBlock = String(source[footerStart.lowerBound...])
        #expect(footerBlock.contains("model.startScan(userInitiated: true)"))
        #expect(footerBlock.contains(".disabled(!model.canStartScan)"))
        #expect(!footerBlock.contains("model.startScan()"))
    }
}

/// 暂停时选中目录：扫描根本没开始，面板和整理窗口都不能说「没有需要处理的项目」。
@MainActor
@Suite("暂停时授权目录")
struct PausedAuthorizationTests {
    private func makeModel(settings: AppSettings) async -> AppModel {
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )
        await model.bootstrap()
        return model
    }

    @Test("维护暂停时选目录：面板与整理窗口都提示还没检查过，恢复后扫描并给出正常结论")
    func authorizingWhilePausedIsNotClean() async throws {
        let directory = try TestDirectory(name: "paused-auth-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf")

        var settings = AppSettings.default
        settings.autoSortEnabled = false
        settings.isPaused = true
        let model = await makeModel(settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()

        // 扫描被暂停挡住：没有任何条目，也没有扫描问题记录。
        #expect(!model.isScanning)
        #expect(model.reviewItems.isEmpty)
        #expect(model.lastScanIssue == nil)

        let panel = MenuBarStatusContent.from(model)
        #expect(panel.notice == .notScannedYet)
        #expect(panel.headline == .unknown)
        #expect(ReviewEmptyState.from(model) == .unconfirmed(.notScannedYet))

        // 恢复后真的扫一次，才可以说「没有需要处理」。
        await model.setPaused(false)
        await requireIdle(model)
        #expect(model.reviewItems.map(\.file.displayName) == ["report.pdf"])
        #expect(MenuBarStatusContent.from(model).headline == .count(1))
    }

    @Test("第一次扫描被暂停打断：结果同样只能算「还没查过」")
    func pausingDuringFirstScanIsNotClean() async throws {
        let directory = try TestDirectory(name: "paused-midscan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf")

        var settings = AppSettings.default
        settings.autoSortEnabled = false
        // 扫描停在稳定观察这一步，保证暂停发生在扫描中途，而不是扫描已经结束之后。
        let gate = FirstScanGate()
        defer { gate.release() }
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false,
            scanWait: { _ in gate.waitIfFirst() }
        )
        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        try await awaitCondition("扫描进入稳定观察") { gate.entered.isSet }

        await model.setPaused(true)
        gate.release()
        await model.waitUntilIdle()

        // abortScan 有意不记「被取消」，所以这里既没有条目，也没有任何结论。
        #expect(model.reviewItems.isEmpty)
        #expect(model.lastCompletedScanGrantID != model.grant?.id)
        #expect(MenuBarStatusContent.from(model).notice == .notScannedYet)
        #expect(ReviewEmptyState.from(model) == .unconfirmed(.notScannedYet))
    }
}

/// 让第一次扫描停在稳定观察上，用于确定性地「在扫描中途」暂停。
private final class FirstScanGate: @unchecked Sendable {
    let entered = StopFlag()
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var released = false

    func waitIfFirst() {
        let alreadyReleased = lock.withLock { released }
        entered.set()
        guard !alreadyReleased else { return }
        _ = semaphore.wait(timeout: .now() + 10)
    }

    func release() {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !released else { return false }
            released = true
            return true
        }
        if shouldSignal { semaphore.signal() }
    }
}
