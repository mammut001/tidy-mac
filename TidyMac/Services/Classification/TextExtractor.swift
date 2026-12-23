import Foundation
import PDFKit
import UniformTypeIdentifiers

/// 文字提取协议。测试实现可返回失败、变慢或给出过期内容。
protocol ContentExtracting: Sendable {
    /// 提取受限文字片段。不读取全文后再截断。
    func extract(
        url: URL,
        relativePath: String,
        expectedVersion: FileVersion,
        limits: ExtractionLimits,
        isCancelled: @Sendable () -> Bool
    ) throws -> ExtractedContent

    /// 该文件是否属于本次支持分析的类型。
    func supports(relativePath: String) -> Bool
}

struct ExtractionLimits: Sendable, Equatable {
    var maxTextBytes: Int
    var maxPDFBytes: Int
    var maxPDFPages: Int
    var maxPromptCharacters: Int

    static func from(_ thresholds: AppThresholds) -> ExtractionLimits {
        ExtractionLimits(
            maxTextBytes: thresholds.maxTextBytes,
            maxPDFBytes: thresholds.maxPDFBytes,
            maxPDFPages: thresholds.maxPDFPages,
            maxPromptCharacters: thresholds.maxPromptCharacters
        )
    }
}

/// 真实提取器。
///
/// 约束：
/// - 纯文本用受限读取（最多 `maxTextBytes`），不是 `Data(contentsOf:)` 读全量。
/// - PDF 逐页读取，最多前 `maxPDFPages` 页，不先取整份 `PDFDocument.string`。
/// - 全程检查取消；PDFKit 是同步 API，取消只能在页与页之间生效。
/// - Word／RTF／OpenDocument／Pages 与 PDF 共用文件大小上限（`maxPDFBytes`），见 `RichDocumentText`。
struct DocumentTextExtractor: ContentExtracting {
    static let supportedExtensions: Set<String> = ["txt", "md"]

    func supports(relativePath: String) -> Bool {
        let ext = (relativePath as NSString).pathExtension.lowercased()
        return Self.supportedExtensions.contains(ext) || ext == "pdf"
            || RichDocumentText.supportedExtensions.contains(ext)
    }

    func extract(
        url: URL,
        relativePath: String,
        expectedVersion: FileVersion,
        limits: ExtractionLimits,
        isCancelled: @Sendable () -> Bool
    ) throws -> ExtractedContent {
        guard supports(relativePath: relativePath) else {
            throw ClassificationFailure.extractionFailed(.unsupportedType)
        }
        guard try FileInspection.fileType(at: url) == .regular else {
            throw ClassificationFailure.extractionFailed(.notRegularFile)
        }

        let ext = (relativePath as NSString).pathExtension.lowercased()
        let raw: (text: String, truncated: Bool)
        if ext == "pdf" {
            raw = try extractPDF(url: url, version: expectedVersion, limits: limits, isCancelled: isCancelled)
        } else if RichDocumentText.supportedExtensions.contains(ext) {
            raw = try extractRichDocument(url: url, ext: ext, version: expectedVersion, limits: limits)
        } else {
            raw = try extractPlainText(url: url, limits: limits)
        }

        if isCancelled() { throw ClassificationFailure.cancelled }

        // 统一在最后做字符数与空白规范化，避免各处重复。
        let normalized = Self.normalize(raw.text, limit: limits.maxPromptCharacters)
        guard !normalized.text.isEmpty else {
            throw ClassificationFailure.extractionFailed(.noText)
        }

        return ExtractedContent(
            text: normalized.text,
            wasTruncated: raw.truncated || normalized.didTruncate,
            extractorVersion: ClassificationVersions.extractor
        )
    }

    // MARK: 纯文本

    private func extractPlainText(
        url: URL,
        limits: ExtractionLimits
    ) throws -> (String, Bool) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ClassificationFailure.extractionFailed(.unreadable)
        }
        defer { try? handle.close() }

        // 受限读取：只取前 maxTextBytes 字节。
        let data: Data
        do {
            data = try handle.read(upToCount: limits.maxTextBytes) ?? Data()
        } catch {
            throw ClassificationFailure.extractionFailed(.unreadable)
        }
        guard !data.isEmpty else {
            throw ClassificationFailure.extractionFailed(.noText)
        }

        // 二进制判断：出现 NUL 视为二进制，交回人工判断。
        if data.contains(0) {
            throw ClassificationFailure.extractionFailed(.undecodable)
        }

        // 判断是否被截断（还有更多数据）。
        let hasMore = (try? handle.read(upToCount: 1)).map { !$0.isEmpty } ?? false

        let decoded = Self.decodeUTF8(data)
        guard let decoded else {
            throw ClassificationFailure.extractionFailed(.undecodable)
        }
        return (decoded, hasMore)
    }

    /// UTF-8 解码，处理 BOM 与截断在多字节中间的情况。
    static func decodeUTF8(_ data: Data) -> String? {
        var bytes = Array(data)

        // 去掉 UTF-8 BOM
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }

        // 截断可能落在多字节字符中间：逐步去掉尾部不完整字节。
        // 最多回退 3 字节（UTF-8 单字符最长 4 字节）。
        for trim in 0...min(3, bytes.count) {
            let candidate = bytes.prefix(bytes.count - trim)
            if let text = String(bytes: candidate, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    // MARK: PDF

    private func extractPDF(
        url: URL,
        version: FileVersion,
        limits: ExtractionLimits,
        isCancelled: @Sendable () -> Bool
    ) throws -> (String, Bool) {
        guard version.size <= Int64(limits.maxPDFBytes) else {
            throw ClassificationFailure.extractionFailed(.tooLarge(limit: Int64(limits.maxPDFBytes)))
        }

        // PDFDocument 只在这个同步调用内存在，不跨 actor 传递。
        guard let document = PDFDocument(url: url) else {
            throw ClassificationFailure.extractionFailed(.unreadable)
        }
        if document.isEncrypted || document.isLocked {
            throw ClassificationFailure.extractionFailed(.encrypted)
        }

        var collected = ""
        let pageCount = min(document.pageCount, limits.maxPDFPages)
        var truncated = document.pageCount > limits.maxPDFPages

        for index in 0..<pageCount {
            if isCancelled() { throw ClassificationFailure.cancelled }

            guard let page = document.page(at: index) else { continue }
            if let text = page.string, !text.isEmpty {
                collected += text
                collected += "\n"
            }
            // 已经远超字符上限就停止，不必读完全部页。
            if collected.count >= limits.maxPromptCharacters * 2 {
                truncated = true
                break
            }
        }

        guard !collected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // 可能是扫描件或损坏文档。不自动引入 OCR。
            throw ClassificationFailure.extractionFailed(.noText)
        }
        return (collected, truncated)
    }

    // MARK: Word／RTF／OpenDocument／Pages

    private func extractRichDocument(
        url: URL,
        ext: String,
        version: FileVersion,
        limits: ExtractionLimits
    ) throws -> (String, Bool) {
        guard version.size <= Int64(limits.maxPDFBytes) else {
            throw ClassificationFailure.extractionFailed(.tooLarge(limit: Int64(limits.maxPDFBytes)))
        }
        let text: String
        do {
            if ext == RichDocumentText.pagesExtension {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                // 解压后的数据量也设上限：压缩包可能「小文件、大内容」。
                text = try RichDocumentText.pagesText(data: data, maxOutputBytes: limits.maxPDFBytes * 4)
            } else if let type = RichDocumentText.attributedStringTypes[ext] {
                // .docx／.odt 也是 zip：系统读取器会整包解压解析，先按声明的解压后大小拦一道。
                if RichDocumentText.zipBackedExtensions.contains(ext) {
                    try RichDocumentText.checkDeclaredExpansion(url: url, maxUncompressedBytes: limits.maxPDFBytes * 4)
                }
                text = try RichDocumentText.attributedText(url: url, type: type)
            } else {
                throw ClassificationFailure.extractionFailed(.unsupportedType)
            }
        } catch let failure as ClassificationFailure {
            throw failure
        } catch RichDocumentText.Failure.tooLarge {
            throw ClassificationFailure.extractionFailed(.tooLarge(limit: Int64(limits.maxPDFBytes)))
        } catch {
            throw ClassificationFailure.extractionFailed(.unreadable)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClassificationFailure.extractionFailed(.noText)
        }
        return (text, false)
    }

    // MARK: 规范化

    /// 去除 NUL、合并连续空白，并截到字符上限。
    static func normalize(_ text: String, limit: Int) -> (text: String, didTruncate: Bool) {
        let stripped = text.replacingOccurrences(of: "\u{0}", with: "")
        let collapsed = stripped
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0B}" })
            .joined(separator: " ")

        guard collapsed.count > limit else {
            return (collapsed, false)
        }
        return (String(collapsed.prefix(limit)), true)
    }

    /// 文件名同样限制长度，且不发送路径。
    static func safeFileName(_ name: String, limit: Int = 128) -> String {
        let stripped = name.replacingOccurrences(of: "\u{0}", with: "")
        guard stripped.count > limit else { return stripped }
        return String(stripped.prefix(limit))
    }
}
