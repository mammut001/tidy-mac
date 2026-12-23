import AppKit
import Compression
import Foundation

/// Word、RTF、OpenDocument、Pages 的文字提取。
///
/// 全部在本机、只读、有大小上限：
/// - Word（.doc/.docx）、RTF、OpenDocument（.odt）交给 macOS 自带的文档读取器（`NSAttributedString`）。
/// - Pages（单文件格式，其实是 zip）：正文存在 `Index/Document.iwa`——Apple 的 snappy 分块 + protobuf 格式。
///   这里只解出正文存储（TSWP.StorageArchive，类型 2001）里的字符串，不渲染、不执行任何内容。
enum RichDocumentText {
    /// 这些扩展名由本类型处理。
    static let attributedStringTypes: [String: NSAttributedString.DocumentType] = [
        "docx": .officeOpenXML,
        "doc": .docFormat,
        "rtf": .rtf,
        "odt": .openDocument,
    ]
    static let pagesExtension = "pages"

    static var supportedExtensions: Set<String> {
        Set(attributedStringTypes.keys).union([pagesExtension])
    }

    enum Failure: Error, Equatable {
        case unreadable
        case notAnArchive
        case missingEntry
        case tooLarge
        case corrupt
    }

    // MARK: Word / RTF / ODT

    /// 这些扩展名的文件其实是 zip 包：正文解析前要先看包里的解压后大小。
    static let zipBackedExtensions: Set<String> = ["docx", "odt"]

    static func attributedText(url: URL, type: NSAttributedString.DocumentType) throws -> String {
        do {
            let string = try NSAttributedString(
                url: url,
                options: [.documentType: type],
                documentAttributes: nil
            )
            return string.string
        } catch {
            throw Failure.unreadable
        }
    }

    /// 检查 Word（.docx）与 OpenDocument（.odt）压缩包里声明的解压后总大小。
    ///
    /// 系统文档读取器会在应用内解压并解析整个包，一个几百 KB 的文件就能把内存吃光；
    /// 提取在同步调用里完成，20 秒的分析时限拦不住它。所以解析前先看中央目录里各条目
    /// 声明的解压后大小（不只看 `.xml`：正文部件的名字来自关系文件，可以是任意扩展名）。
    ///
    /// 声明的数值可以伪造，这一层挡住的是普通压缩炸弹，不是所有精心构造的文件。
    static func checkDeclaredExpansion(url: URL, maxUncompressedBytes: Int) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw Failure.unreadable
        }
        let zip: ZipArchive
        do {
            zip = try ZipArchive(data: data)
        } catch Failure.tooLarge {
            throw Failure.tooLarge
        } catch {
            // 目录读不出来（不是 zip、中央目录损坏）：交给上层当作读不了。
            throw Failure.unreadable
        }
        var total = 0
        for entry in zip.entries {
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, sum <= maxUncompressedBytes else { throw Failure.tooLarge }
            total = sum
        }
    }

    // MARK: Pages

    /// 从单文件 Pages 文档里取出正文文字。`maxOutputBytes` 限制解压后的数据量（防压缩炸弹）。
    static func pagesText(data: Data, maxOutputBytes: Int) throws -> String {
        let zip = try ZipArchive(data: data)
        guard let entry = zip.entry(named: "Index/Document.iwa") else { throw Failure.missingEntry }
        let iwa = try zip.contents(of: entry, maxBytes: maxOutputBytes)
        let stream = try IWorkArchive.decompress(iwa, maxBytes: maxOutputBytes)
        let texts = try IWorkArchive.storageTexts(in: stream)
        return texts.map(cleanIWorkText).joined(separator: "\n")
    }

    /// iWork 正文里夹着对象占位符、段落分隔符等控制字符。
    static func cleanIWorkText(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xFFFC, 0x0000...0x0008, 0x000B, 0x000C, 0x000E...0x001F:
                scalars.append(" ")
            case 0x2028, 0x2029:
                scalars.append("\n")
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}

// MARK: - Zip（只读、只支持 stored 与 deflate）

/// 只读的 zip 目录读取器。
///
/// 只按需读取：结束记录和中央目录在文件尾部，条目内容只在 `contents(of:)` 时取出；
/// 不把整个文件复制进内存（清理功能会检查几 GB 的压缩包，`data` 通常是内存映射的）。
/// 不支持 zip64：超过 4 GB 或 65535 个条目的压缩包视为无法检查（调用方按「不确定就不动」处理）。
struct ZipArchive {
    struct Entry: Equatable {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int

        var isDirectory: Bool { name.hasSuffix("/") }
    }

    let data: Data
    let entries: [Entry]

    /// 最多读多少个条目：再多就不当作普通压缩包检查。
    static let maxEntries = 20_000

    init(data: Data) throws {
        self.data = data
        let count = data.count
        guard count >= 22 else { throw RichDocumentText.Failure.notAnArchive }
        // 找「中央目录结束记录」：从尾部往前找签名 0x06054b50（注释最长 64 KB）。
        var eocd: Int?
        var i = count - 22
        let lowerBound = max(0, count - 22 - 65_535)
        while i >= lowerBound {
            if Self.u32(data, i) == 0x0605_4B50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard let end = eocd else { throw RichDocumentText.Failure.notAnArchive }
        let entryCount = Int(Self.u16(data, end + 10))
        let directoryOffset = Self.u32(data, end + 16)
        // zip64 的标记值：真正的数值在扩展记录里，这里不支持。
        guard entryCount != 0xFFFF, directoryOffset != 0xFFFF_FFFF, entryCount <= Self.maxEntries else {
            throw RichDocumentText.Failure.tooLarge
        }
        var offset = Int(directoryOffset)
        var entries: [Entry] = []
        entries.reserveCapacity(entryCount)
        for _ in 0..<entryCount {
            guard offset + 46 <= count, Self.u32(data, offset) == 0x0201_4B50 else {
                throw RichDocumentText.Failure.corrupt
            }
            let method = Self.u16(data, offset + 10)
            let compressed = Int(Self.u32(data, offset + 20))
            let uncompressed = Int(Self.u32(data, offset + 24))
            let nameLength = Int(Self.u16(data, offset + 28))
            let extraLength = Int(Self.u16(data, offset + 30))
            let commentLength = Int(Self.u16(data, offset + 32))
            let local = Int(Self.u32(data, offset + 42))
            guard offset + 46 + nameLength <= count else { throw RichDocumentText.Failure.corrupt }
            let start = data.startIndex + offset + 46
            let name = String(decoding: data[start..<(start + nameLength)], as: UTF8.self)
            entries.append(Entry(name: name, method: method, compressedSize: compressed,
                                 uncompressedSize: uncompressed, localHeaderOffset: local))
            offset += 46 + nameLength + extraLength + commentLength
        }
        self.entries = entries
    }

    func entry(named name: String) -> Entry? {
        entries.first { $0.name == name }
    }

    func contents(of entry: Entry, maxBytes: Int) throws -> Data {
        guard entry.uncompressedSize <= maxBytes, entry.compressedSize <= maxBytes else {
            throw RichDocumentText.Failure.tooLarge
        }
        let header = entry.localHeaderOffset
        guard header + 30 <= data.count, Self.u32(data, header) == 0x0403_4B50 else {
            throw RichDocumentText.Failure.corrupt
        }
        let start = header + 30 + Int(Self.u16(data, header + 26)) + Int(Self.u16(data, header + 28))
        guard start + entry.compressedSize <= data.count else { throw RichDocumentText.Failure.corrupt }
        let base = data.startIndex
        let payload = [UInt8](data[(base + start)..<(base + start + entry.compressedSize)])
        switch entry.method {
        case 0:
            return Data(payload)
        case 8:
            guard entry.uncompressedSize > 0 else { return Data() }
            var output = [UInt8](repeating: 0, count: entry.uncompressedSize)
            // COMPRESSION_ZLIB 在 Apple 的 Compression 里就是不带头的原始 DEFLATE，正是 zip 用的格式。
            let written = compression_decode_buffer(&output, output.count, payload, payload.count, nil, COMPRESSION_ZLIB)
            guard written == entry.uncompressedSize else { throw RichDocumentText.Failure.corrupt }
            return Data(output)
        default:
            throw RichDocumentText.Failure.corrupt
        }
    }

    static func u16(_ d: Data, _ i: Int) -> UInt16 {
        let b = d.startIndex + i
        return UInt16(d[b]) | UInt16(d[b + 1]) << 8
    }

    static func u32(_ d: Data, _ i: Int) -> UInt32 {
        let b = d.startIndex + i
        return UInt32(d[b]) | UInt32(d[b + 1]) << 8 | UInt32(d[b + 2]) << 16 | UInt32(d[b + 3]) << 24
    }
}

// MARK: - iWork 存档（.iwa）

enum IWorkArchive {
    /// TSWP.StorageArchive：正文、文本框里的文字。
    static let storageArchiveType: UInt64 = 2001

    /// .iwa = 一串块：1 字节类型（0）+ 3 字节小端长度 + 原始 snappy 数据。
    static func decompress(_ data: Data, maxBytes: Int) throws -> [UInt8] {
        let bytes = [UInt8](data)
        var output: [UInt8] = []
        var i = 0
        while i < bytes.count {
            guard i + 4 <= bytes.count, bytes[i] == 0 else { throw RichDocumentText.Failure.corrupt }
            let length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16
            i += 4
            guard i + length <= bytes.count else { throw RichDocumentText.Failure.corrupt }
            try Snappy.decompress(bytes[i..<(i + length)], into: &output, maxBytes: maxBytes)
            i += length
        }
        return output
    }

    /// 遍历存档：每个对象是「varint 长度 + ArchiveInfo」，后面按 MessageInfo 依次跟着各条消息。
    static func storageTexts(in stream: [UInt8]) throws -> [String] {
        var texts: [String] = []
        var reader = ProtobufReader(bytes: stream[...])
        while !reader.isAtEnd {
            let infoLength = try reader.length()
            let info = try reader.take(infoLength)
            var messages: [(type: UInt64, length: Int)] = []
            var infoReader = ProtobufReader(bytes: info)
            while !infoReader.isAtEnd {
                let (field, wire) = try infoReader.key()
                if field == 2, wire == 2 {
                    var messageReader = ProtobufReader(bytes: try infoReader.take(try infoReader.length()))
                    var type: UInt64 = 0
                    var length = 0
                    while !messageReader.isAtEnd {
                        let (f, w) = try messageReader.key()
                        if f == 1, w == 0 { type = try messageReader.varint() }
                        else if f == 3, w == 0 { length = try messageReader.length() }
                        else { try messageReader.skip(wire: w) }
                    }
                    messages.append((type, length))
                } else {
                    try infoReader.skip(wire: wire)
                }
            }
            for message in messages {
                let payload = try reader.take(message.length)
                guard message.type == storageArchiveType else { continue }
                var storage = ProtobufReader(bytes: payload)
                while !storage.isAtEnd {
                    let (field, wire) = try storage.key()
                    if field == 3, wire == 2 {
                        let raw = try storage.take(try storage.length())
                        texts.append(String(decoding: raw, as: UTF8.self))
                    } else {
                        try storage.skip(wire: wire)
                    }
                }
            }
        }
        return texts
    }
}

struct ProtobufReader {
    var bytes: ArraySlice<UInt8>

    var isAtEnd: Bool { bytes.isEmpty }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while let byte = bytes.first {
            bytes = bytes.dropFirst()
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            guard shift < 64 else { break }
        }
        throw RichDocumentText.Failure.corrupt
    }

    mutating func key() throws -> (field: UInt64, wire: UInt64) {
        let key = try varint()
        return (key >> 3, key & 7)
    }

    mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.count else { throw RichDocumentText.Failure.corrupt }
        let slice = bytes.prefix(count)
        bytes = bytes.dropFirst(count)
        return slice
    }

    mutating func skip(wire: UInt64) throws {
        switch wire {
        case 0: _ = try varint()
        case 1: _ = try take(8)
        case 2: _ = try take(try length())
        case 5: _ = try take(4)
        default: throw RichDocumentText.Failure.corrupt
        }
    }

    /// 长度字段：varint 装不进 `Int`（≥ 2^63）时当作损坏，绝不 `Int(UInt64)`（那样会直接崩溃）。
    mutating func length() throws -> Int {
        guard let n = Int(exactly: try varint()) else { throw RichDocumentText.Failure.corrupt }
        return n
    }
}

// MARK: - Snappy（原始格式，不带帧）

enum Snappy {
    static func decompress(_ input: ArraySlice<UInt8>, into output: inout [UInt8], maxBytes: Int) throws {
        var reader = ProtobufReader(bytes: input)
        let expected = try reader.length()
        let base = output.count
        // 用减法比较：`base + expected` 在 expected 接近 Int.max 时会溢出崩溃。
        guard expected <= maxBytes - base else { throw RichDocumentText.Failure.tooLarge }
        output.reserveCapacity(base + expected)
        var src = reader.bytes
        func read(_ n: Int) throws -> Int {
            guard src.count >= n else { throw RichDocumentText.Failure.corrupt }
            var value = 0
            for (k, byte) in src.prefix(n).enumerated() { value |= Int(byte) << (8 * k) }
            src = src.dropFirst(n)
            return value
        }
        while let tag = src.first {
            src = src.dropFirst()
            switch tag & 0x03 {
            case 0:
                var length = Int(tag >> 2)
                if length >= 60 { length = try read(length - 59) }
                length += 1
                guard src.count >= length else { throw RichDocumentText.Failure.corrupt }
                output.append(contentsOf: src.prefix(length))
                src = src.dropFirst(length)
            case 1:
                let length = Int((tag >> 2) & 0x07) + 4
                let offset = Int(tag >> 5) << 8 | (try read(1))
                try copy(offset: offset, length: length, base: base, output: &output)
            case 2:
                try copy(offset: try read(2), length: Int(tag >> 2) + 1, base: base, output: &output)
            default:
                try copy(offset: try read(4), length: Int(tag >> 2) + 1, base: base, output: &output)
            }
            guard output.count - base <= expected else { throw RichDocumentText.Failure.corrupt }
        }
        guard output.count - base == expected else { throw RichDocumentText.Failure.corrupt }
    }

    private static func copy(offset: Int, length: Int, base: Int, output: inout [UInt8]) throws {
        guard offset > 0, offset <= output.count - base else { throw RichDocumentText.Failure.corrupt }
        // 允许重叠复制（offset < length），必须逐字节。
        let start = output.count - offset
        for k in 0..<length { output.append(output[start + k]) }
    }
}
