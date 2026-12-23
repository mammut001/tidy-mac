import AppKit
import Compression
import Foundation
import Testing
@testable import TidyMac

/// Word／RTF／OpenDocument／Pages 的文字提取。
///
/// Pages 测试样本由测试自己按格式拼出来（protobuf → snappy → .iwa 分块 → zip），不依赖 Pages 是否安装；
/// 装了 Pages 时，再额外用它自带的模板验证真实文件。
@Suite("富文档文字提取")
struct RichDocumentTextTests {
    // MARK: 样本构造

    private func varint(_ value: Int) -> [UInt8] {
        var v = UInt64(value), out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private func field(_ number: Int, varint value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
    private func field(_ number: Int, bytes: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(bytes.count) + bytes }

    /// 一个对象：ArchiveInfo（含一条 MessageInfo）+ 消息本体。
    private func object(id: Int, type: Int, payload: [UInt8]) -> [UInt8] {
        let messageInfo = field(1, varint: type) + field(3, varint: payload.count)
        let archiveInfo = field(1, varint: id) + field(2, bytes: messageInfo)
        return varint(archiveInfo.count) + archiveInfo + payload
    }

    private func storage(_ texts: [String]) -> [UInt8] {
        field(1, varint: 0) + texts.flatMap { field(3, bytes: Array($0.utf8)) }
    }

    /// 只用字面量编码的 snappy（合法的 snappy 流）。
    private func snappyLiterals(_ data: [UInt8]) -> [UInt8] {
        var out = varint(data.count)
        var i = 0
        while i < data.count {
            let n = min(60, data.count - i)
            out.append(UInt8((n - 1) << 2))
            out += data[i..<(i + n)]
            i += n
        }
        return out
    }

    private func iwa(_ stream: [UInt8]) -> [UInt8] {
        let compressed = snappyLiterals(stream)
        return [0, UInt8(compressed.count & 0xFF), UInt8((compressed.count >> 8) & 0xFF), UInt8(compressed.count >> 16)] + compressed
    }

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16) }

    /// 单条目的 zip；`deflate` 时用原始 DEFLATE（方法 8）。
    private func zip(name: String, contents: [UInt8], deflate: Bool, declaredSize: Int? = nil) -> Data {
        var payload = contents
        if deflate {
            var buffer = [UInt8](repeating: 0, count: contents.count + 1024)
            let n = compression_encode_buffer(&buffer, buffer.count, contents, contents.count, nil, COMPRESSION_ZLIB)
            payload = Array(buffer.prefix(n))
        }
        let nameBytes = Array(name.utf8)
        let method = deflate ? 8 : 0
        let size = declaredSize ?? contents.count
        let local = le32(0x0403_4B50) + le16(20) + le16(0) + le16(method) + le32(0) + le32(0)
            + le32(payload.count) + le32(size) + le16(nameBytes.count) + le16(0) + nameBytes
        let central = le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(method) + le32(0) + le32(0)
            + le32(payload.count) + le32(size) + le16(nameBytes.count) + le16(0) + le16(0)
            + le16(0) + le16(0) + le32(0) + le32(0) + nameBytes
        let centralOffset = local.count + payload.count
        let eocd = le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1)
            + le32(central.count) + le32(centralOffset) + le16(0)
        return Data(local + payload + central + eocd)
    }

    private func samplePages(deflate: Bool) -> Data {
        let stream = object(id: 1, type: 1, payload: field(1, varint: 7))   // 其他类型的对象：应被跳过
            + object(id: 2, type: 2001, payload: storage(["2026 年第三季度报告\u{2029}Quarterly report\u{FFFC}", "发票 Invoice #42"]))
        return zip(name: "Index/Document.iwa", contents: iwa(stream), deflate: deflate)
    }

    // MARK: Pages

    @Test("Pages：从 stored 与 deflate 两种 zip 里取出正文", arguments: [false, true])
    func pagesTextFromSyntheticDocument(deflate: Bool) throws {
        let text = try RichDocumentText.pagesText(data: samplePages(deflate: deflate), maxOutputBytes: 1 << 20)
        #expect(text.contains("2026 年第三季度报告"))
        #expect(text.contains("Quarterly report"))
        #expect(text.contains("发票 Invoice #42"))
        #expect(!text.contains("\u{FFFC}"))
    }

    @Test func snappyBackReferencesAreExpanded() throws {
        // "abc" 字面量 + 偏移 3、长度 6 的复制（与已输出部分重叠）→ "abcabcabc"
        let encoded: [UInt8] = [9, (3 - 1) << 2, 0x61, 0x62, 0x63, UInt8((6 - 4) << 2 | 1), 3]
        var out: [UInt8] = []
        try Snappy.decompress(encoded[...], into: &out, maxBytes: 100)
        #expect(String(decoding: out, as: UTF8.self) == "abcabcabc")
    }

    @Test func oversizedOrBrokenArchivesAreRejected() {
        // 声称解压后 200 MB：在分配内存之前就拒绝。
        let bomb = zip(name: "Index/Document.iwa", contents: [1, 2, 3], deflate: false, declaredSize: 200 << 20)
        #expect(throws: RichDocumentText.Failure.tooLarge) {
            try RichDocumentText.pagesText(data: bomb, maxOutputBytes: 1 << 20)
        }
        #expect(throws: RichDocumentText.Failure.notAnArchive) {
            try RichDocumentText.pagesText(data: Data("not a zip".utf8), maxOutputBytes: 1 << 20)
        }
        let noBody = zip(name: "Metadata/Properties.plist", contents: [1], deflate: false)
        #expect(throws: RichDocumentText.Failure.missingEntry) {
            try RichDocumentText.pagesText(data: noBody, maxOutputBytes: 1 << 20)
        }
        // snappy 声明的长度和实际不符：视为损坏，不输出半截内容。
        var out: [UInt8] = []
        #expect(throws: RichDocumentText.Failure.corrupt) {
            try Snappy.decompress([10, 0, 0x61][...], into: &out, maxBytes: 100)
        }
    }

    // MARK: 损坏的 varint

    /// 10 字节、最高位还带 1 的 varint：值是 2^64-1，装不进 `Int`。旧代码 `Int(UInt64)` 在这里直接崩溃。
    private var oversizedVarint: [UInt8] { [UInt8](repeating: 0xFF, count: 9) + [0x01] }
    /// 9 个 0x7F 加一个 0x00：正好是 `Int.max`。
    private var intMaxVarint: [UInt8] { [UInt8](repeating: 0xFF, count: 9) + [0x00] }

    @Test("长度字段装不进 Int（≥ 2^63）时当作损坏，不崩溃：对象长度、MessageInfo 长度、消息长度、正文长度、跳过的字段各试一次")
    func oversizedVarintsAreCorrupt() throws {
        let bad = oversizedVarint
        func assertCorrupt(_ stream: [UInt8], _ label: String) {
            #expect(throws: RichDocumentText.Failure.corrupt, "\(label)") {
                _ = try IWorkArchive.storageTexts(in: stream)
            }
        }
        // 1. 对象（ArchiveInfo）的长度。
        assertCorrupt(bad, "对象长度")
        // 2. MessageInfo 的长度（field 2, wire 2）。
        let infoBadMessage = varint(1 << 3) + varint(1) + varint(2 << 3 | 2) + bad
        assertCorrupt(varint(infoBadMessage.count) + infoBadMessage, "MessageInfo 长度")
        // 3. MessageInfo 里的消息长度（field 3, wire 0）。
        let messageInfoBadLength = field(1, varint: 2001) + varint(3 << 3) + bad
        let archiveBadLength = field(1, varint: 1) + field(2, bytes: messageInfoBadLength)
        assertCorrupt(varint(archiveBadLength.count) + archiveBadLength, "消息长度")
        // 4. 正文存储里的字段长度（field 3, wire 2）。
        let storageBad = varint(3 << 3 | 2) + bad
        let messageInfoOk = field(1, varint: 2001) + field(3, varint: storageBad.count)
        let archiveOk = field(1, varint: 1) + field(2, bytes: messageInfoOk)
        assertCorrupt(varint(archiveOk.count) + archiveOk + storageBad, "正文长度")
        // 5. 跳过别的字段（wire 2）时的长度。
        let infoBadSkip = field(1, varint: 1) + varint(5 << 3 | 2) + bad
        assertCorrupt(varint(infoBadSkip.count) + infoBadSkip, "跳过字段的长度")

        // 对照：同样的结构，长度正常时照常取到文字。
        let good = object(id: 1, type: 2001, payload: storage(["正常"]))
        #expect(try IWorkArchive.storageTexts(in: good) == ["正常"])
    }

    @Test("Snappy：声明长度装不进 Int 时是损坏，第二块接近 Int.max 时是太大；都只报错，不崩溃")
    func snappyOversizedLengthsAreRejected() throws {
        // 直接给 Snappy 一个装不进 Int 的长度。
        var out: [UInt8] = []
        #expect(throws: RichDocumentText.Failure.corrupt) {
            try Snappy.decompress(oversizedVarint[...], into: &out, maxBytes: 100)
        }
        // 第一块正常（3 字节），第二块声明 Int.max：`base + expected` 会溢出。
        let first = iwa([0x61, 0x62, 0x63])
        let second = [0] + [UInt8(intMaxVarint.count & 0xFF), UInt8((intMaxVarint.count >> 8) & 0xFF),
                            UInt8(intMaxVarint.count >> 16)] + intMaxVarint
        out = []
        #expect(throws: RichDocumentText.Failure.tooLarge) {
            try IWorkArchive.decompress(Data(first + second), maxBytes: 1 << 20)
        }
    }

    @Test("装了 Pages 时，用它自带的模板验证真实文件")
    func realPagesTemplatesIfInstalled() throws {
        let root = URL(fileURLWithPath: "/Applications/Pages.app/Contents/SharedSupport/Templates")
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        let templates = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "template" }.prefix(12)
        for url in templates {
            let text = try RichDocumentText.pagesText(data: Data(contentsOf: url), maxOutputBytes: 64 << 20)
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(url.lastPathComponent) 没取到文字")
        }
    }

    // MARK: Word／RTF／OpenDocument，经由真实提取器

    @Test("Word、RTF、OpenDocument、Pages 都能经提取器取到文字", arguments: ["docx", "doc", "rtf", "odt", "pages"])
    func extractorReadsRichDocuments(ext: String) throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("样本.\(ext)")
        if ext == "pages" {
            try samplePages(deflate: true).write(to: url)
        } else {
            let type = try #require(RichDocumentText.attributedStringTypes[ext])
            let source = NSAttributedString(string: "2026 年第三季度报告 Quarterly report\n发票 Invoice #42")
            let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: type])
            try data.write(to: url)
        }

        let extractor = DocumentTextExtractor()
        #expect(extractor.supports(relativePath: "样本.\(ext)"))
        let limits = ExtractionLimits(maxTextBytes: 64 * 1024, maxPDFBytes: 10 << 20, maxPDFPages: 5, maxPromptCharacters: 4000)
        let content = try extractor.extract(
            url: url,
            relativePath: "样本.\(ext)",
            expectedVersion: try FileInspection.version(at: url),
            limits: limits,
            isCancelled: { false }
        )
        #expect(content.text.contains("2026 年第三季度报告"))
        #expect(content.text.contains("Invoice #42"))
        #expect(content.extractorVersion == ClassificationVersions.extractor)
    }

    @Test func richDocumentsOverTheSizeLimitAreNotRead() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("大文件.pages")
        try samplePages(deflate: false).write(to: url)
        let limits = ExtractionLimits(maxTextBytes: 1024, maxPDFBytes: 16, maxPDFPages: 1, maxPromptCharacters: 100)
        #expect(throws: ClassificationFailure.self) {
            try DocumentTextExtractor().extract(
                url: url, relativePath: "大文件.pages",
                expectedVersion: try FileInspection.version(at: url),
                limits: limits, isCancelled: { false }
            )
        }
    }

    // MARK: Word／OpenDocument 的压缩炸弹

    @Test("Word 与 OpenDocument：声明的解压后大小超过上限就不交给系统读取器", arguments: ["docx", "odt"])
    func zipBackedDocumentsWithHugeDeclaredExpansionAreRejected(ext: String) throws {
        let dir = try TestDirectory(name: "zipbomb-\(UUID().uuidString)")
        defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("季度报告.\(ext)")
        // 几百 KB 的文件，正文部件声明解压后 200 MB：系统读取器会整包解压解析。
        let body = [UInt8](repeating: 0x61, count: 200 * 1024)
        try zip(name: "word/document.xml", contents: body, deflate: true, declaredSize: 200 << 20).write(to: url)

        let limits = ExtractionLimits(maxTextBytes: 64 * 1024, maxPDFBytes: 1 << 20, maxPDFPages: 5, maxPromptCharacters: 4000)
        #expect(throws: ClassificationFailure.extractionFailed(.tooLarge(limit: 1 << 20))) {
            try DocumentTextExtractor().extract(
                url: url, relativePath: "季度报告.\(ext)",
                expectedVersion: try FileInspection.version(at: url),
                limits: limits, isCancelled: { false }
            )
        }
    }

    @Test("解压上限按包里所有条目算：正文部件的名字可以不是 .xml")
    func declaredExpansionCountsEveryEntry() throws {
        let dir = try TestDirectory(name: "zipentry-\(UUID().uuidString)")
        defer { dir.cleanup() }
        // 正文部件的路径来自关系文件，扩展名不固定：只查 .xml 条目会漏掉。
        let url = dir.root.appendingPathComponent("部件.bin")
        try zip(name: "word/media/blob.bin", contents: [1, 2, 3], deflate: false, declaredSize: 8 << 20).write(to: url)
        #expect(throws: RichDocumentText.Failure.tooLarge) {
            try RichDocumentText.checkDeclaredExpansion(url: url, maxUncompressedBytes: 4 << 20)
        }

        // 对照：同样的包，声明大小在上限内时通过。
        let small = dir.root.appendingPathComponent("小部件.bin")
        try zip(name: "word/document.xml", contents: [1, 2, 3], deflate: true).write(to: small)
        try RichDocumentText.checkDeclaredExpansion(url: small, maxUncompressedBytes: 4 << 20)
    }

    @Test("不是 zip 的 docx 当作读不了，交给人工判断")
    func nonArchiveWordFileIsUnreadable() throws {
        let dir = try TestDirectory(name: "notzip-\(UUID().uuidString)")
        defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("坏文件.docx")
        try Data("this is not a zip".utf8).write(to: url)
        #expect(throws: RichDocumentText.Failure.unreadable) {
            try RichDocumentText.checkDeclaredExpansion(url: url, maxUncompressedBytes: 4 << 20)
        }
    }
}
