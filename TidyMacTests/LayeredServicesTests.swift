import Foundation
import Testing
@testable import TidyMac

/// 从 AppModel 拆出来的纯服务层：计划构建与已归档文件索引。
@Suite("分层服务：PlanBuilder 与 FiledFileIndex")
struct LayeredServicesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func version(_ seed: UInt64) -> FileVersion {
        FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: 10,
            modifiedAt: now,
            statusChangedAt: now
        )
    }

    private func folder(_ name: String, seed: UInt64) -> TopLevelFolder {
        TopLevelFolder(
            id: name,
            relativePath: name,
            displayName: name,
            version: version(seed),
            directItemCount: 2,
            sampleChildren: [],
            isCompanionWebFolder: false
        )
    }

    // MARK: PlanBuilder

    @Test @MainActor func archiveDirectoryNameCoversKindsFoldersAndUnknown() {
        #expect(PlanBuilder.archiveDirectoryName(for: FileKind.documents.categoryID) == FileKind.documents.directoryName)
        #expect(PlanBuilder.archiveDirectoryName(for: FolderArchive.categoryID) == FolderArchive.directoryName)
        #expect(PlanBuilder.archiveDirectoryName(for: "no-such-category") == nil)
        // AppModel 的旧入口转发到同一份规则。
        #expect(AppModel.archiveDirectoryName(for: FolderArchive.categoryID) == FolderArchive.directoryName)
    }

    @Test func folderPlanArchivesIntoFoldersDirectory() throws {
        let grantID = UUID()
        let plan = try PlanBuilder.folderPlan(
            action: .archive,
            folderIDs: ["项目A"],
            available: [folder("项目A", seed: 1), folder("项目B", seed: 2)],
            grantID: grantID,
            now: now
        )
        #expect(plan.grantID == grantID)
        #expect(plan.targetCategoryID == FolderArchive.categoryID)
        #expect(plan.items.map(\.targetRelativePath) == ["\(FolderArchive.directoryName)/项目A"])
        #expect(plan.items.allSatisfy { $0.isDirectory })
        #expect(plan.collisionPolicy == .skip)
        #expect(plan.createdAt == now)
    }

    @Test func folderPlanRejectsEmptyStaleAndRestore() {
        let available = [folder("项目A", seed: 1)]
        #expect(throws: PlanBuilder.Failure.nothingSelected) {
            try PlanBuilder.folderPlan(action: .trash, folderIDs: [], available: available, grantID: UUID(), now: now)
        }
        #expect(throws: PlanBuilder.Failure.unavailableSelection) {
            try PlanBuilder.folderPlan(action: .trash, folderIDs: ["已不在"], available: available, grantID: UUID(), now: now)
        }
        #expect(throws: PlanBuilder.Failure.mixedActions) {
            try PlanBuilder.folderPlan(action: .restore, folderIDs: ["项目A"], available: available, grantID: UUID(), now: now)
        }
    }

    @Test func reviewPlanRequiresSomethingSelected() {
        #expect(throws: PlanBuilder.Failure.nothingSelected) {
            try PlanBuilder.reviewPlan(action: .trash, items: [], fallbackCategoryID: nil, grantID: UUID(), now: now)
        }
        #expect(throws: PlanBuilder.Failure.nothingSelected) {
            try PlanBuilder.selection(ids: [], from: [], categoryOverrides: [:])
        }
        #expect(throws: PlanBuilder.Failure.unavailableSelection) {
            try PlanBuilder.selection(ids: [UUID()], from: [], categoryOverrides: [:])
        }
    }

    // MARK: FiledFileIndex

    @Test func collectListsOnlyRegularFilesInCategoryFolders() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let fm = FileManager.default
        let docs = dir.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try fm.createDirectory(at: docs.appendingPathComponent("子目录"), withIntermediateDirectories: true)
        try "x".write(to: docs.appendingPathComponent("报告.pdf"), atomically: true, encoding: .utf8)
        try "x".write(to: docs.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        try dir.writeFile("顶层.pdf")

        let filed = FiledFileIndex.collect(root: dir.root)
        #expect(filed.map(\.relativePath) == ["\(FileKind.documents.directoryName)/报告.pdf"])
        #expect(filed.first?.currentKind == .documents)
    }

    @Test func sensitiveProbeFindsMisplacedSecretsOnly() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let fm = FileManager.default
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root) == false)

        let safe = dir.root.appendingPathComponent(FileKind.safeBox.directoryName, isDirectory: true)
        try fm.createDirectory(at: safe, withIntermediateDirectories: true)
        try "k".write(to: safe.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)
        // 已经在安全箱里的不算放错。
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root) == false)

        let docs = dir.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try "k".write(to: docs.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root))
    }

    @Test func categoryFolderIsUnusableForPlainFile() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let missing = dir.root.appendingPathComponent("文档")
        #expect(FiledFileIndex.categoryFolderIsUnusable(missing) == false)
        try dir.writeFile("文档")
        #expect(FiledFileIndex.categoryFolderIsUnusable(missing))
    }
}
