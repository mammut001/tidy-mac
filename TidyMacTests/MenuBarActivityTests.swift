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
        let noon = Calendar.current.startOfDay(for: now).addingTimeInterval(12 * 3600)
        let sameDay = noon.addingTimeInterval(-3600)
        #expect(MenuBarActivity.compactTimeText(sameDay, now: noon).contains(":"))

        let otherDay = noon.addingTimeInterval(-3 * 86_400)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        #expect(MenuBarActivity.compactTimeText(otherDay, now: noon) == formatter.string(from: otherDay))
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
