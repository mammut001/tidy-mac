import Foundation

/// 从 Swift 源码里取出所有字符串字面量（含插值里嵌套的字面量），供本地化检查使用。
///
/// 不是完整的 Swift 解析器，只认这些：行注释、块注释（可嵌套）、普通字符串、多行字符串、
/// 原始字符串（`#"…"#`）以及字符串插值 `\( … )`。插值部分在结果里统一替换成 `{}`，
/// 与字符串目录里的格式占位符（`%@`、`%lld`…）归一化后可以直接比较。
struct SwiftLiteral: Equatable {
    let file: String
    let line: Int
    /// 插值换成 `{}`、转义已还原后的文本。
    let text: String
    /// 是否是多行字符串或原始字符串（这两类在本项目里只用于数据：正则、模型提示词）。
    let isMultilineOrRaw: Bool
}

enum SwiftLiteralScanner {
    static func literals(in source: String, file: String) -> [SwiftLiteral] {
        var scanner = Cursor(chars: Array(source.unicodeScalars), file: file)
        scanner.scanCode(untilCloseParen: false)
        return scanner.found
    }

    private struct Cursor {
        let chars: [Unicode.Scalar]
        let file: String
        var index = 0
        var line = 1
        var found: [SwiftLiteral] = []

        init(chars: [Unicode.Scalar], file: String) {
            self.chars = chars
            self.file = file
        }

        func peek(_ offset: Int = 0) -> Unicode.Scalar? {
            let i = index + offset
            return i < chars.count ? chars[i] : nil
        }

        mutating func advance() {
            if chars[index] == "\n" { line += 1 }
            index += 1
        }

        /// 读代码，直到文件结束；`untilCloseParen` 时读到与插值开头配对的 `)` 为止。
        mutating func scanCode(untilCloseParen: Bool) {
            var depth = 0
            while let c = peek() {
                if c == "/" && peek(1) == "/" {
                    while let n = peek(), n != "\n" { _ = n; advance() }
                } else if c == "/" && peek(1) == "*" {
                    skipBlockComment()
                } else if c == "#" && (peek(1) == "\"" || peek(1) == "#") {
                    scanRawString()
                } else if c == "\"" {
                    scanString()
                } else if untilCloseParen && c == "(" {
                    depth += 1; advance()
                } else if untilCloseParen && c == ")" {
                    if depth == 0 { advance(); return }
                    depth -= 1; advance()
                } else {
                    advance()
                }
            }
        }

        mutating func skipBlockComment() {
            var depth = 0
            while let c = peek() {
                if c == "/" && peek(1) == "*" { depth += 1; advance(); advance(); continue }
                if c == "*" && peek(1) == "/" {
                    depth -= 1; advance(); advance()
                    if depth == 0 { return }
                    continue
                }
                advance()
            }
        }

        mutating func scanRawString() {
            let startLine = line
            var hashes = 0
            while peek() == "#" { hashes += 1; advance() }
            guard peek() == "\"" else { return }
            let multiline = peek(1) == "\"" && peek(2) == "\""
            let quoteCount = multiline ? 3 : 1
            for _ in 0..<quoteCount { advance() }
            var text = ""
            while let c = peek() {
                if c == "\"" {
                    // 结束需要 quoteCount 个引号再跟 hashes 个 #
                    var ok = true
                    for q in 0..<quoteCount where peek(q) != "\"" { ok = false }
                    for h in 0..<hashes where peek(quoteCount + h) != "#" { ok = false }
                    if ok {
                        for _ in 0..<(quoteCount + hashes) { advance() }
                        found.append(SwiftLiteral(file: file, line: startLine, text: text, isMultilineOrRaw: true))
                        return
                    }
                }
                text.unicodeScalars.append(c)
                advance()
            }
        }

        mutating func scanString() {
            let startLine = line
            let multiline = peek(1) == "\"" && peek(2) == "\""
            if multiline { advance(); advance(); advance() } else { advance() }
            var text = ""
            while let c = peek() {
                if c == "\\" {
                    let next = peek(1)
                    if next == "(" {
                        advance(); advance()
                        scanCode(untilCloseParen: true)
                        text += "{}"
                        continue
                    }
                    advance()
                    if let n = peek() {
                        switch n {
                        case "n": text += "\n"
                        case "t": text += "\t"
                        case "\"": text += "\""
                        case "\\": text += "\\"
                        case "'": text += "'"
                        case "0": text += "\0"
                        default: text.unicodeScalars.append(n)
                        }
                        advance()
                    }
                    continue
                }
                if multiline {
                    if c == "\"" && peek(1) == "\"" && peek(2) == "\"" {
                        advance(); advance(); advance()
                        found.append(SwiftLiteral(file: file, line: startLine, text: text, isMultilineOrRaw: true))
                        return
                    }
                } else if c == "\"" {
                    advance()
                    found.append(SwiftLiteral(file: file, line: startLine, text: text, isMultilineOrRaw: false))
                    return
                } else if c == "\n" {
                    // 不应出现：单行字符串跨行。保守地结束，避免整份文件错位。
                    return
                }
                text.unicodeScalars.append(c)
                advance()
            }
        }
    }
}

enum LocalizationText {
    /// 是否含有汉字（中日韩统一表意文字基本区与扩展 A）。
    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    /// 字符串目录里的格式占位符，按出现顺序（位置参数 `%2$@` 归一成 `%@`）。
    static func placeholders(in text: String) -> [String] {
        let pattern = #"%(?:\d+\$)?(?:lld|llu|ld|lu|d|u|@|\.?\d*f|lf|s)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = text as NSString
        let cleaned = text.replacingOccurrences(of: "%%", with: "")
        let cleanedNS = cleaned as NSString
        _ = ns
        return regex.matches(in: cleaned, range: NSRange(location: 0, length: cleanedNS.length)).map {
            let raw = cleanedNS.substring(with: $0.range)
            return raw.replacingOccurrences(of: #"\d+\$"#, with: "", options: .regularExpression)
        }
    }

    /// 目录键 → 与源码字面量可比较的形式：占位符换成 `{}`，`%%` 还原成 `%`。
    static func normalizedKey(_ key: String) -> String {
        let pattern = #"%(?:\d+\$)?(?:lld|llu|ld|lu|d|u|@|\.?\d*f|lf|s)"#
        return key
            .replacingOccurrences(of: "%%", with: "\u{1}")
            .replacingOccurrences(of: pattern, with: "{}", options: .regularExpression)
            .replacingOccurrences(of: "\u{1}", with: "%")
    }
}
