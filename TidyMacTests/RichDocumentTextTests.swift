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
}
