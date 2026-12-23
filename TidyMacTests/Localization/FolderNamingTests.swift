import Foundation
import Testing
@testable import TidyMac

/// 磁盘文件夹名按授权时的界面语言固定；旧授权一律保持简体中文。
@Suite("分类文件夹的命名语言", .serialized)
struct FolderNamingTests {
    @Test func interfaceLanguagePicksMatchingNaming() {
        #expect(FolderNaming.forInterfaceLanguage(["en"]).language == .en)
        #expect(FolderNaming.forInterfaceLanguage(["fr-CA"]).language == .fr)
        #expect(FolderNaming.forInterfaceLanguage(["ja"]).language == .ja)
        #expect(FolderNaming.forInterfaceLanguage(["ko"]).language == .ko)
        #expect(FolderNaming.forInterfaceLanguage(["hi"]).language == .hi)
        #expect(FolderNaming.forInterfaceLanguage(["zh-Hans"]) == .legacy)
        #expect(FolderNaming.forInterfaceLanguage(["zh-Hant"]) == .legacy)
        // 没有对应界面语言时回落到中文（与旧版一致），而不是随便挑一种。
        #expect(FolderNaming.forInterfaceLanguage(["de", "es"]) == .legacy)
        #expect(FolderNaming.forInterfaceLanguage([]) == .legacy)
    }

    @Test func legacyNamesAreUnchanged() {
        let names = FileKind.allCases.map { FolderNaming.legacy.directoryName(for: $0) }
        #expect(names == ["文档", "软件", "图片", "音视频", "压缩包", "安全箱", "待确认"])
        #expect(FolderNaming.legacy.folderArchiveDirectoryName == "文件夹")
    }

    @Test("每种语言的目录名互不重复、都是合法文件名", arguments: FolderNaming.Language.allCases)
    func namesAreDistinctAndValid(language: FolderNaming.Language) {
        let naming = FolderNaming(language: language)
        let names = FileKind.allCases.map(naming.directoryName(for:)) + [naming.folderArchiveDirectoryName]
        #expect(Set(names).count == names.count)
        for name in names {
            #expect(!name.isEmpty)
            #expect(!name.contains("/") && !name.contains(":") && !name.hasPrefix("."))
            #expect(name == name.trimmingCharacters(in: .whitespaces))
        }
    }

    @Test func activeNamingDrivesFileKindDirectoryName() {
        FolderNaming.$taskOverride.withValue(FolderNaming(language: .en)) {
            #expect(FileKind.documents.directoryName == "Documents")
            #expect(FolderArchive.directoryName == "Folders")
        }
        FolderNaming.$taskOverride.withValue(.legacy) {
            #expect(FileKind.documents.directoryName == "文档")
            #expect(FolderArchive.directoryName == "文件夹")
        }
    }

    @Test func grantWithoutFolderLanguageDecodesAsLegacy() throws {
        let grant = DirectoryGrant(bookmark: Data(), displayPath: "/tmp/x", createdAt: Date(timeIntervalSince1970: 0))
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
        json.removeValue(forKey: "folderLanguage")
        let decoded = try JSONDecoder().decode(DirectoryGrant.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.folderNaming == .legacy)
    }

    @Test func detectKeepsExistingFoldersLanguage() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let fm = FileManager.default
        // 空目录：用界面语言。
        #expect(FolderNaming.detect(in: dir.root, fallback: FolderNaming(language: .en)).language == .en)
        // 已经有中文分类文件夹：即使界面是英文，也沿用中文，不另起一套。
        try fm.createDirectory(at: dir.root.appendingPathComponent("文档"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.root.appendingPathComponent("图片"), withIntermediateDirectories: true)
        #expect(FolderNaming.detect(in: dir.root, fallback: FolderNaming(language: .en)) == .legacy)
        // 同名的普通文件不算文件夹。
        let other = try TestDirectory()
        defer { other.cleanup() }
        try other.writeFile("書類")
        #expect(FolderNaming.detect(in: other.root, fallback: .legacy) == .legacy)
        try fm.createDirectory(at: other.root.appendingPathComponent("画像"), withIntermediateDirectories: true)
        #expect(FolderNaming.detect(in: other.root, fallback: .legacy).language == .ja)
    }

    @Test("法语界面下目录里只有同名的 Documents／Images 时仍用法语命名")
    func detectPrefersFallbackOnSharedNamesForFrench() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let fm = FileManager.default
        // 「Documents」在英文和法文里同名：只靠它分不出用户用的是哪种命名。
        try fm.createDirectory(at: directory.root.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.root.appendingPathComponent("Images"), withIntermediateDirectories: true)

        // 界面是法文：沿用界面语言，创建「Applications」「Médias」「Coffre-fort」。
        #expect(FolderNaming.detect(in: directory.root, fallback: FolderNaming(language: .fr)).language == .fr)
        // 界面是英文：同样的目录仍按英文命名（「Apps」「Media」「Safe Box」）。
        #expect(FolderNaming.detect(in: directory.root, fallback: FolderNaming(language: .en)).language == .en)
    }

    @Test("中文与其他语言同名目录打平时仍然优先中文")
    func detectKeepsChineseOnTies() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let fm = FileManager.default
        // 中文「图片」与日文「画像」各一个：数量打平，旧版行为（中文优先）必须保持，
        // 即使界面语言是日文。
        try fm.createDirectory(at: directory.root.appendingPathComponent("图片"), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.root.appendingPathComponent("画像"), withIntermediateDirectories: true)

        #expect(FolderNaming.detect(in: directory.root, fallback: FolderNaming(language: .ja)) == .legacy)
    }
}
