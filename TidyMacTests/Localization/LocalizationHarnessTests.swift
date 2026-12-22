import Foundation
import Testing
@testable import TidyMac

/// 本地化的硬性规矩，随普通测试一起跑；任何一条不满足，整个测试就失败。
///
/// 规矩（详见 docs/LOCALIZATION.md）：
/// 1. 源语言是简体中文。所有给人看的中文都必须进字符串目录 `Localizable.xcstrings`：
///    SwiftUI 的字面量（`Text("…")`、`Button("…")`、`.help("…")`）会自动进；
///    其余地方用 `String(localized: "…")`。
/// 2. 不是给人看的中文（磁盘上的文件夹名、文件名匹配关键词、模型提示词）是**数据**，
///    同一行写 `// l10n:data`，或用 `// l10n:data-begin` … `// l10n:data-end` 包住。
/// 3. 目录里的每一条都要有 en、fr、ja、ko、hi 的译文，状态为 translated；
///    占位符的种类和个数与中文一致；en、fr、hi 里带数字的句子要给出单复数变体。
/// 4. 目录里不留源码已经不用的条目。
///
/// 改了界面文字后运行 `scripts/l10n-sync.sh`，它会把新文字同步进目录并列出缺的译文。
@Suite("本地化 harness")
struct LocalizationHarnessTests {
    static let targetLanguages = ["en", "fr", "ja", "ko", "hi"]
    /// 这些语言有单复数之分：带 `%lld` 的句子必须给出 one／other 两种写法。
    static let pluralLanguages: Set<String> = ["en", "fr", "hi"]
    /// 不应出现汉字的语言（日语会正常使用汉字，不在此列）。
    static let nonHanLanguages: Set<String> = ["en", "fr", "ko", "hi"]

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Localization
            .deletingLastPathComponent()   // TidyMacTests
            .deletingLastPathComponent()
    }

    static var catalogURL: URL {
        repoRoot.appendingPathComponent("TidyMac/Resources/Localizable.xcstrings")
    }

    // MARK: 读取

    struct Entry {
        let key: String
        let shouldTranslate: Bool
        let extractionState: String?
        let localizations: [String: Any]
    }

    static func loadCatalog() throws -> (sourceLanguage: String, entries: [Entry]) {
        let data = try Data(contentsOf: catalogURL)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = json["strings"] as? [String: [String: Any]] ?? [:]
        let entries = strings.map { key, value in
            Entry(
                key: key,
                shouldTranslate: (value["shouldTranslate"] as? Bool) ?? true,
                extractionState: value["extractionState"] as? String,
                localizations: value["localizations"] as? [String: Any] ?? [:]
            )
        }
        return (json["sourceLanguage"] as? String ?? "", entries.sorted { $0.key < $1.key })
    }

    /// 需要翻译的条目：有文字内容或中文标点（纯占位符、纯 ASCII 符号除外）。
    static func needsTranslation(_ entry: Entry) -> Bool {
        guard entry.shouldTranslate else { return false }
        let stripped = LocalizationText.normalizedKey(entry.key).replacingOccurrences(of: "{}", with: "")
        // 有字母，或有非 ASCII 字符（中文标点「」，、。在别的语言里也要换）。
        return stripped.unicodeScalars.contains { CharacterSet.letters.contains($0) || $0.value > 127 }
    }

    struct SourceLiteral {
        let literal: SwiftLiteral
        let isData: Bool
    }

    /// 产品源码（不含只在开发版编译的 DevTools）里所有带汉字的字面量。
    static func hanLiterals() throws -> [SourceLiteral] {
        let root = repoRoot.appendingPathComponent("TidyMac")
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var result: [SourceLiteral] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            if relative.contains("/DevTools/") { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            let lines = source.components(separatedBy: "\n")
            var dataLines = Set<Int>()
            var inRegion = false
            for (i, line) in lines.enumerated() {
                if line.contains("l10n:data-begin") { inRegion = true }
                if inRegion || line.contains("// l10n:data") { dataLines.insert(i + 1) }
                if line.contains("l10n:data-end") { inRegion = false }
            }
            for literal in SwiftLiteralScanner.literals(in: source, file: relative)
            where LocalizationText.containsHan(literal.text) {
                result.append(SourceLiteral(literal: literal, isData: dataLines.contains(literal.line)))
            }
        }
        return result
    }

    // MARK: 规矩 1、2：给人看的中文都进了目录

    @Test("源码里给人看的中文都在字符串目录里")
    func everyUserFacingHanLiteralIsInCatalog() throws {
        let keys = Set(try Self.loadCatalog().entries.map { LocalizationText.normalizedKey($0.key) })
        let missing = try Self.hanLiterals()
            .filter { !$0.isData && !keys.contains($0.literal.text) }
            .map { "\($0.literal.file):\($0.literal.line)  \($0.literal.text)" }
        #expect(missing.isEmpty, """
        这些中文没有进字符串目录（共 \(missing.count) 处）。
        给人看的：改用 String(localized:) 或 SwiftUI 字面量，然后运行 scripts/l10n-sync.sh；
        是数据：同一行加 // l10n:data。
        \(missing.prefix(80).joined(separator: "\n"))
        """)
    }

    @Test("多行与原始字符串里的中文必须标成数据")
    func multilineHanIsMarkedData() throws {
        let unmarked = try Self.hanLiterals()
            .filter { $0.literal.isMultilineOrRaw && !$0.isData }
            .map { "\($0.literal.file):\($0.literal.line)" }
        #expect(unmarked.isEmpty, "多行／原始字符串不能被提取进目录，含中文时请标 l10n:data：\n\(unmarked.joined(separator: "\n"))")
    }

    // MARK: 规矩 3：译文齐全、占位符一致

    @Test("字符串目录的源语言是简体中文，且每条都有显式的中文条目")
    func sourceLanguageIsSimplifiedChinese() throws {
        let catalog = try Self.loadCatalog()
        #expect(catalog.sourceLanguage == "zh-Hans")
        // 应用的开发语言是英文（不支持的语言回落到英文）。中文因此必须有自己的字符串表，
        // 否则中文用户查表落空、回落到英文。scripts/l10n-sync.sh 会自动补齐。
        let missing = catalog.entries.filter { $0.localizations["zh-Hans"] == nil }.map(\.key)
        #expect(missing.isEmpty, "缺中文条目（运行 scripts/l10n-sync.sh 补齐）：\(missing.prefix(20))")
    }

    @Test("测试宿主以简体中文运行，中文界面能查到中文（含带数字的句子）")
    func testHostRunsInChinese() {
        #expect(Bundle.main.preferredLocalizations.first == "zh-Hans")
        #expect(String(localized: "刚刚") == "刚刚")
        // 带数字的句子在别的语言有单复数变体：中文必须照样是中文，不能回落成英文。
        let count = 3
        let size = "1 MB"
        #expect(String(localized: "已选择 \(count) 个 · \(size)") == "已选择 3 个 · 1 MB")
        #expect(String(localized: "\(count) 个 · \(size)") == "3 个 · 1 MB")
    }

    @Test("别的语言有单复数变体的条目，中文也写成变体")
    func chinesePluralEntriesMirrorOtherLanguages() throws {
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries {
            let othersUsePlural = entry.localizations.contains { lang, value in
                lang != "zh-Hans" && ((value as? [String: Any])?["variations"] != nil)
            }
            guard othersUsePlural else { continue }
            let zh = entry.localizations["zh-Hans"] as? [String: Any]
            if zh?["variations"] == nil { problems.append(entry.key) }
        }
        #expect(problems.isEmpty, "这些条目的中文不是变体，中文界面会显示英文（运行 scripts/l10n-sync.sh 修复）：\n\(problems.joined(separator: "\n"))")
    }

    /// 取出某语言的译文；有单复数变体时返回各变体。
    static func values(of entry: Entry, language: String) -> (states: [String], values: [String], plural: Set<String>)? {
        guard let loc = entry.localizations[language] as? [String: Any] else { return nil }
        if let unit = loc["stringUnit"] as? [String: Any] {
            return ([unit["state"] as? String ?? ""], [unit["value"] as? String ?? ""], [])
        }
        if let variations = loc["variations"] as? [String: Any],
           let plural = variations["plural"] as? [String: [String: Any]] {
            var states: [String] = [], values: [String] = []
            for (_, v) in plural {
                let unit = v["stringUnit"] as? [String: Any] ?? [:]
                states.append(unit["state"] as? String ?? "")
                values.append(unit["value"] as? String ?? "")
            }
            return (states, values, Set(plural.keys))
        }
        return nil
    }

    @Test("每一条都有五种语言的完整译文", arguments: targetLanguages)
    func everyEntryIsTranslated(language: String) throws {
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where Self.needsTranslation(entry) {
            guard let found = Self.values(of: entry, language: language) else {
                problems.append("缺译文：\(entry.key)")
                continue
            }
            if found.states.contains(where: { $0 != "translated" }) || found.values.contains(where: \.isEmpty) {
                problems.append("未完成：\(entry.key)")
            }
            let source = LocalizationText.placeholders(in: entry.key).sorted()
            for value in found.values where LocalizationText.placeholders(in: value).sorted() != source {
                problems.append("占位符不一致：\(entry.key) → \(value)")
            }
            if Self.nonHanLanguages.contains(language) {
                for value in found.values where LocalizationText.containsHan(value) {
                    problems.append("译文里还有汉字：\(entry.key) → \(value)")
                }
            }
            if language == "ja", found.values.contains(entry.key), entry.key.count > 4, LocalizationText.containsHan(entry.key) {
                // 日文与中文写法完全相同且较长，几乎可以肯定是没翻译。
                problems.append("日文与中文完全相同：\(entry.key)")
            }
            if Self.pluralLanguages.contains(language), entry.key.contains("%lld"),
               LocalizationText.placeholders(in: entry.key).filter({ $0 == "%lld" }).count == 1,
               !found.plural.isSuperset(of: ["one", "other"]) {
                problems.append("缺单复数变体（one/other）：\(entry.key)")
            }
        }
        #expect(problems.isEmpty, "\(language) 有 \(problems.count) 处问题：\n\(problems.prefix(60).joined(separator: "\n"))")
    }

    // MARK: 术语一致

    @Test("产品术语在每种语言里说法一致（glossary.json）", arguments: targetLanguages)
    func glossaryTermsAreConsistent(language: String) throws {
        let url = Self.repoRoot.appendingPathComponent("TidyMacTests/Localization/glossary.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let terms = try #require(json["terms"] as? [String: [String: String]])
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where Self.needsTranslation(entry) {
            guard let found = Self.values(of: entry, language: language) else { continue }
            for (source, targets) in terms where entry.key.contains(source) {
                guard let target = targets[language] else { continue }
                for value in found.values where !value.localizedCaseInsensitiveContains(target) {
                    problems.append("「\(source)」应译作「\(target)」：\(entry.key) → \(value)")
                }
            }
        }
        #expect(problems.isEmpty, "\(language) 术语不一致 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("只含「清理」不含「整理」的条目，日语不用「整理」，韩语不用「정리」")
    func cleanupIsDistinctFromSortInJaAndKo() throws {
        let allowList: Set<String> = []
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where Self.needsTranslation(entry) {
            guard entry.key.contains("清理"), !entry.key.contains("整理"), !allowList.contains(entry.key) else { continue }
            if let ja = Self.values(of: entry, language: "ja") {
                for value in ja.values where value.contains("整理") {
                    problems.append("ja 清理不应译作「整理」：\(entry.key) → \(value)")
                }
            }
            if let ko = Self.values(of: entry, language: "ko") {
                for value in ko.values where value.contains("정리") {
                    problems.append("ko 清理不应译作「정리」：\(entry.key) → \(value)")
                }
            }
        }
        #expect(problems.isEmpty, "「清理」与「整理」混用 \(problems.count) 处：\n\(problems.prefix(60).joined(separator: "\n"))")
    }

    // MARK: 规矩 4：不留死条目

    @Test("字符串目录不含过时的「测试目录」或「试用构建」文案")
    func catalogHasNoPrototypeTestFolderWording() throws {
        let allowedTrialKeys: Set<String> = [
            "这是本机构建的试用版，没有带发布签名公钥，应用内更新未启用。",
        ]
        let offenders = try Self.loadCatalog().entries.map(\.key).filter { key in
            // 注意「测试用」里也包含连续两字「试用」，须排除模拟器测试副本和 Playwright 文案。
            let hasTrialWording = key.replacingOccurrences(of: "测试用", with: "").contains("试用")
            return key.contains("测试目录") || key.contains("试用构建")
                || (hasTrialWording && !allowedTrialKeys.contains(key))
        }
        #expect(offenders.isEmpty, "字符串目录里残留过时原型措辞：\n\(offenders.joined(separator: "\n"))")
    }

    @Test("目录里没有源码已经不用的条目")
    func catalogHasNoStaleEntries() throws {
        let stale = try Self.loadCatalog().entries
            .filter { $0.extractionState == "stale" }
            .map(\.key)
        #expect(stale.isEmpty, "这些条目源码里已经不用了，请从目录删掉（scripts/l10n-sync.sh --prune）：\n\(stale.joined(separator: "\n"))")
    }

    @Test("清理与自动整理文案不无条件承诺都能找回或恢复")
    func restoreClaimsAreConditional() throws {
        let targets = [
            "TidyMac/Features/Cleanup/CleanupWindow.swift",
            "TidyMac/App/TidyMacApp.swift",
        ]
        let literals = try Self.hanLiterals().filter { item in
            let text = item.literal.text
            return targets.contains { item.literal.file.hasSuffix($0) } && text.contains("「整理记录」")
        }
        #expect(literals.count == 3, "应命中清理页头、清理确认框和自动整理开启确认框三条文案，实际 \(literals.count) 条")
        for item in literals {
            let text = item.literal.text
            #expect(!text.contains("都能"), "不能承诺「都能」：\(item.literal.file):\(item.literal.line) \(text)")
            #expect(!text.contains("找回"), "应改为有条件的移回／恢复说法：\(item.literal.file):\(item.literal.line) \(text)")
            #expect(text.contains("废纸篓"), "应说明与废纸篓相关的恢复前提：\(item.literal.file):\(item.literal.line) \(text)")
        }
    }

    // MARK: 系统会选中哪种语言

    /// 用户的语言偏好 → 系统实际给 Tidy Mac 选的界面语言。
    /// 中文用户必须拿到中文（应用包里要有 zh-Hans.lproj）；不支持的语言回落到英文，而不是中文。
    @Test("系统按用户偏好选中正确的界面语言", arguments: [
        (["zh-Hans-CN"], "zh-Hans"),
        (["zh-Hans"], "zh-Hans"),
        (["en-US"], "en"),
        (["en-GB"], "en"),
        (["fr-FR"], "fr"),
        (["fr-CA"], "fr"),
        (["ja-JP"], "ja"),
        (["ko-KR"], "ko"),
        (["hi-IN"], "hi"),
        (["de-DE"], "en"),
        (["de-DE", "fr-FR"], "fr"),
    ])
    func systemPicksExpectedLanguage(preferences: [String], expected: String) {
        let bundle = Bundle(for: AppModel.self)
        let picked = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferences).first
        #expect(picked == expected, "偏好 \(preferences) 选中了 \(picked ?? "nil")；应用包语言：\(bundle.localizations)")
    }

    // MARK: 产物：每种语言都真的编进了应用

    @Test("应用包里有六种语言", arguments: ["zh-Hans"] + targetLanguages)
    func bundleContainsLanguage(language: String) throws {
        let bundle = Bundle(for: AppModel.self)
        let path = try #require(bundle.path(forResource: language, ofType: "lproj"), "应用包里没有 \(language).lproj")
        let localized = try #require(Bundle(path: path))
        // 一条一定存在的界面文字：每种语言的表里都取得到；非中文时不等于中文原文。
        let value = localized.localizedString(forKey: "文件去哪了", value: "<missing>", table: nil)
        #expect(value != "<missing>")
        if language != "zh-Hans" { #expect(value != "文件去哪了") }
    }
}
