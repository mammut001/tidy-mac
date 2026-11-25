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
}
