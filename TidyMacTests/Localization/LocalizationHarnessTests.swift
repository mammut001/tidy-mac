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

    // MARK: 措辞：会误导人的译文

    /// 一条条目的全部译文（带单复数变体时逐个返回）。
    static func allValues(_ entry: Entry, _ language: String) -> [String] {
        Self.values(of: entry, language: language)?.values ?? []
    }

    /// 含这些词的条目说的是删除／清理，不该再用「整理」的说法。
    static let cleanupWording: [String] = ["清理", "清掉", "清干净", "不能清", "没清"]

    @Test("说的是删除／清理的条目，日语不用「整理」，韩语不用「정리」")
    func cleanupWordingNeverReusesSortTerms() throws {
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where Self.needsTranslation(entry) {
            guard !entry.key.contains("整理"),
                  Self.cleanupWording.contains(where: { entry.key.contains($0) }) else { continue }
            for value in Self.allValues(entry, "ja") where value.contains("整理") {
                problems.append("ja 删除／清理不应译作「整理」：\(entry.key) → \(value)")
            }
            for value in Self.allValues(entry, "ko") where value.contains("정리") {
                problems.append("ko 删除／清理不应译作「정리」：\(entry.key) → \(value)")
            }
        }
        #expect(problems.isEmpty, "删除／清理与整理混用 \(problems.count) 处：\n\(problems.prefix(60).joined(separator: "\n"))")
    }

    @Test("法语说「放回原处」时要讲清放回哪里")
    func frenchRestoreSaysWhereTo() throws {
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where entry.key.contains("放回原处") {
            // 指 Finder 菜单命令「Remettre」的条目照原样写命令名，不在此列。
            for value in Self.allValues(entry, "fr")
            where !value.contains("Finder") && !value.contains("en place") && !value.contains("à leur place") {
                problems.append("\(entry.key) → \(value)")
            }
        }
        #expect(problems.isEmpty, "法语的恢复说法没说清放回哪里，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("「不能选」的行要说明不能选，不能只说可能正在使用")
    func notSelectableRowsSaySo() throws {
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries
        where Self.needsTranslation(entry) && entry.key.contains("不能选") {
            for value in Self.allValues(entry, "en") where !value.localizedCaseInsensitiveContains("select") {
                problems.append("en 少了「不能选」：\(entry.key) → \(value)")
            }
            for value in Self.allValues(entry, "fr") where !value.localizedCaseInsensitiveContains("sélectionn") {
                problems.append("fr 少了「不能选」：\(entry.key) → \(value)")
            }
            for value in Self.allValues(entry, "hi")
            where !value.contains("चुन") && !value.contains("चयन") {
                problems.append("hi 少了「不能选」：\(entry.key) → \(value)")
            }
        }
        #expect(problems.isEmpty, "这些行没说清为什么不能勾选，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("英语里没有「Move to Trash can be put back」这种破碎句")
    func englishTrashSentencesAreGrammatical() throws {
        let broken = ["Move to Trash can be put back", "Moving to the Trash can be put back"]
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries where Self.needsTranslation(entry) {
            for value in Self.allValues(entry, "en") where broken.contains(where: { value.contains($0) }) {
                problems.append("\(entry.key) → \(value)")
            }
        }
        #expect(problems.isEmpty, "英语废纸篓说明不成句，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("帮助里的清理说明和页面名要和界面上的叫法一致，且不指向不存在的菜单栏")
    func helpUsesRealMenuAndPageNames() throws {
        let entries = try Self.loadCatalog().entries
        let helpKey = "整理只移动文件；删除只发生在「清理」窗口。可通过菜单栏面板「清理…」、⌘4 或主窗口侧栏打开。"
            + "打开页面不会默认勾选任何项，删什么都由你决定；移到废纸篓不会立即释放磁盘空间，清空废纸篓后才会腾出空间。"
            + "各页面分别处理：概览（显示磁盘占用、可腾出空间和最大的几项；可以用「清理建议项…」把各页的建议项一次移到废纸篓，动手前先让你确认）；下载目录（重复副本、安装包、压缩包等，移到废纸篓）；"
            + "开发者空间（目录表里写明的缓存和更新包，移到废纸篓或直接删除）；模拟器（缓存和日志直接删除，抹掉内容或删除设备在终端运行确认后的脚本）；"
            + "项目构建产物（依赖和编译输出，移到废纸篓或直接删除，Rust target 也可精简）；AI 会话（本机对话记录，移到废纸篓）；"
            + "Git 工作树（已合并且无改动的工作树，在终端运行确认后的脚本）；临时文件（/tmp 和系统临时文件夹里的陈旧文件，移到废纸篓或直接删除）。"
            + "涉及终端的操作都会先请你确认，且无法撤销。"
        let entry = try #require(entries.first { $0.key == helpKey }, "帮助里的清理说明找不到")
        let obsoleteMenuPath: [String: String] = [
            "en": "Sort › Clean Up…", "fr": "Ranger › Nettoyer…", "ja": "整理 › クリーンアップ…",
            "ko": "정리 › 청소…", "hi": "व्यवस्थित करें › सफ़ाई…",
        ]
        var problems: [String] = []
        for (language, forbidden) in obsoleteMenuPath {
            for value in Self.allValues(entry, language) {
                if !value.contains("⌘4") {
                    problems.append("\(language) 缺少快捷键 ⌘4 → \(value)")
                }
                if value.contains(forbidden) {
                    problems.append("\(language) 不应再写不存在的菜单路径「\(forbidden)」→ \(value)")
                }
            }
        }
        // 帮助里列出的页面名要和侧栏一致。
        for needle in ["Overview (", "Downloads (", "Developer space (", "Simulator (",
                       "Project Build Output (", "AI Sessions (", "Git Worktrees (", "Temporary Files ("] {
            for value in Self.allValues(entry, "en") where !value.contains(needle) {
                problems.append("en 页面名对不上「\(needle)」→ \(value)")
            }
        }
        for value in Self.allValues(entry, "hi") where !value.contains("सारांश (") {
            problems.append("hi 概览应译作「सारांश (」→ \(value)")
        }
        // 韩语要分清「移动」和「删除」，并说明删什么由用户决定。
        for value in Self.allValues(entry, "ko") where !value.contains("무엇을 삭제할지는 직접 결정합니다") {
            problems.append("ko 少了「删什么由你决定」→ \(value)")
        }
        #expect(problems.isEmpty, "帮助里的菜单／页面名和界面对不上，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("帮助「清理」一节里引用的按钮名和各语言的实际按钮译文一字不差")
    func helpQuotesActualButtonTitles() throws {
        let entries = try Self.loadCatalog().entries
        let helpKey = "整理只移动文件；删除只发生在「清理」窗口。可通过菜单栏面板「清理…」、⌘4 或主窗口侧栏打开。"
            + "打开页面不会默认勾选任何项，删什么都由你决定；移到废纸篓不会立即释放磁盘空间，清空废纸篓后才会腾出空间。"
            + "各页面分别处理：概览（显示磁盘占用、可腾出空间和最大的几项；可以用「清理建议项…」把各页的建议项一次移到废纸篓，动手前先让你确认）；下载目录（重复副本、安装包、压缩包等，移到废纸篓）；"
            + "开发者空间（目录表里写明的缓存和更新包，移到废纸篓或直接删除）；模拟器（缓存和日志直接删除，抹掉内容或删除设备在终端运行确认后的脚本）；"
            + "项目构建产物（依赖和编译输出，移到废纸篓或直接删除，Rust target 也可精简）；AI 会话（本机对话记录，移到废纸篓）；"
            + "Git 工作树（已合并且无改动的工作树，在终端运行确认后的脚本）；临时文件（/tmp 和系统临时文件夹里的陈旧文件，移到废纸篓或直接删除）。"
            + "涉及终端的操作都会先请你确认，且无法撤销。"
        let helpEntry = try #require(entries.first { $0.key == helpKey }, "帮助里的清理说明找不到")
        let buttonKeys = ["清理…", "清理建议项…"]
        var problems: [String] = []
        for buttonKey in buttonKeys {
            let buttonEntry = try #require(entries.first { $0.key == buttonKey }, "按钮条目「\(buttonKey)」找不到")
            for language in ["zh-Hans"] + Self.targetLanguages {
                let buttonTitles = Self.allValues(buttonEntry, language)
                let helpTexts = Self.allValues(helpEntry, language)
                guard !buttonTitles.isEmpty, !helpTexts.isEmpty else {
                    problems.append("\(language) 缺少「\(buttonKey)」或帮助文案译文")
                    continue
                }
                for buttonTitle in buttonTitles {
                    for helpText in helpTexts where !helpText.contains(buttonTitle) {
                        problems.append("\(language) 帮助里未包含按钮「\(buttonKey)」的译文「\(buttonTitle)」")
                    }
                }
            }
        }
        #expect(problems.isEmpty, "帮助里引用的按钮名与实际按钮不一致，共 \(problems.count) 处：\n\(problems.joined(separator: "\n"))")
    }

    @Test("永久删除按钮在英、法、印地语里写明是永久删除")
    func permanentDeleteButtonSaysPermanently() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first { $0.key == "直接删除，马上腾出空间" })
        let expectations: [String: String] = ["en": "Permanently", "fr": "définitivement", "hi": "स्थायी"]
        var problems: [String] = []
        for (language, needle) in expectations {
            for value in Self.allValues(entry, language) where !value.localizedCaseInsensitiveContains(needle) {
                problems.append("\(language) 少了「永久」：\(value)")
            }
        }
        #expect(problems.isEmpty, "永久删除按钮没写明不可撤销：\n\(problems.joined(separator: "\n"))")
    }

    @Test("说明「直接删除不能恢复」的条目，英、法译文都要保留这句")
    func permanentDeletionWarnsItCannotBeUndone() throws {
        let frenchRecovery = ["irréversible", "irrécupérable", "ne peut pas être récupéré", "sans récupération"]
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries
        where Self.needsTranslation(entry) && entry.key.contains("直接删除不能恢复") {
            for value in Self.allValues(entry, "en")
            where !value.localizedCaseInsensitiveContains("cannot") && !value.localizedCaseInsensitiveContains("can't") {
                problems.append("en 少了「不能恢复」：\(entry.key) → \(value)")
            }
            for value in Self.allValues(entry, "fr")
            where !frenchRecovery.contains(where: { value.localizedCaseInsensitiveContains($0) }) {
                problems.append("fr 少了「不能恢复」：\(entry.key) → \(value)")
            }
        }
        #expect(problems.isEmpty, "直接删除的不可撤销说明丢了，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("整理的核对结果保存失败时，英语和印地语不说成「清理」")
    func sortCheckSaveFailureDoesNotSayCleanup() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first {
            $0.key.hasPrefix("上次整理的核对结果未能保存")
        })
        var problems: [String] = []
        for value in Self.allValues(entry, "en")
        where value.localizedCaseInsensitiveContains("cleanup") || value.localizedCaseInsensitiveContains("clean up") {
            problems.append("en 说成了清理：\(value)")
        }
        for value in Self.allValues(entry, "hi") where value.contains("सफ़ाई") || value.contains("क्लीनअप") {
            problems.append("hi 说成了清理：\(value)")
        }
        #expect(problems.isEmpty, "整理的结果被说成清理：\n\(problems.joined(separator: "\n"))")
    }

    @Test("归档类别菜单的提示用菜单上的名字")
    func categoryHintMatchesMenuLabel() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first { $0.key == "其中 %lld 项还没选归档类别，请用「归档类别」菜单选择" })
        let expectations: [String: String] = [
            "en": "Archive category", "fr": "Catégorie de classement", "ja": "振り分け先",
            "ko": "보관 카테고리", "hi": "संग्रह श्रेणी",
        ]
        var problems: [String] = []
        for (language, needle) in expectations {
            for value in Self.allValues(entry, language) where !value.contains(needle) {
                problems.append("\(language) 菜单名对不上「\(needle)」→ \(value)")
            }
        }
        #expect(problems.isEmpty, "归档类别菜单的提示对不上菜单标签：\n\(problems.joined(separator: "\n"))")
    }

    @Test("菜单栏大标题的数字标签不限定下载目录")
    func menuBarHeadlineIsFolderNeutral() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first { $0.key == "个下载项可以检查" })
        var problems: [String] = []
        for value in Self.allValues(entry, "en") where value.localizedCaseInsensitiveContains("download") {
            problems.append("en 点名了下载：\(value)")
        }
        for value in Self.allValues(entry, "fr") where value.localizedCaseInsensitiveContains("téléchargement") {
            problems.append("fr 点名了下载：\(value)")
        }
        #expect(problems.isEmpty, "菜单栏大标题不该限定成下载目录（用户可以选别的目录）：\n\(problems.joined(separator: "\n"))")
    }

    @Test("文件太多没法全部检查时，不把它说成「先去清理」")
    func tooManyFilesAdviceIsNotAnInstructionToClean() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first { $0.key.hasPrefix("文件太多，没能全部检查") })
        var problems: [String] = []
        for value in Self.allValues(entry, "en") where value.localizedCaseInsensitiveContains("then clean it up") {
            problems.append("en 还是让用户去清理：\(value)")
        }
        for value in Self.allValues(entry, "fr") where value.localizedCaseInsensitiveContains("puis nettoyez") {
            problems.append("fr 还是让用户去清理：\(value)")
        }
        #expect(problems.isEmpty, "没能确认是否在用，却让人直接清理：\n\(problems.joined(separator: "\n"))")
    }

    @Test("「整理窗口」在五种语言里叫法和别的文案一致")
    func sortingWindowHasOneName() throws {
        let names: [String: String] = [
            "en": "sorting window", "fr": "fenêtre de tri", "ja": "整理ウインドウ",
            "ko": "정리 창", "hi": "व्यवस्थित करने वाली विंडो",
        ]
        var problems: [String] = []
        for entry in try Self.loadCatalog().entries
        where Self.needsTranslation(entry) && entry.key.contains("整理窗口") {
            for (language, needle) in names {
                for value in Self.allValues(entry, language) where !value.localizedCaseInsensitiveContains(needle) {
                    problems.append("\(language) 没叫「\(needle)」：\(entry.key) → \(value)")
                }
            }
        }
        #expect(problems.isEmpty, "「整理窗口」的叫法不一致，共 \(problems.count) 处：\n\(problems.prefix(40).joined(separator: "\n"))")
    }

    @Test("「关闭」按钮和「已关闭」状态在日语、印地语里用不同的词")
    func closeButtonIsNotTheOffStatus() throws {
        let entries = try Self.loadCatalog().entries
        let close = try #require(entries.first { $0.key == "关闭" })
        let off = try #require(entries.first { $0.key == "已关闭" })
        #expect(Self.allValues(close, "ja") == ["閉じる"], "日语「关闭」按钮应译作「閉じる」：\(Self.allValues(close, "ja"))")
        #expect(Self.allValues(close, "hi") == ["बंद करें"], "印地语「关闭」按钮应译作「बंद करें」：\(Self.allValues(close, "hi"))")
        for language in ["ja", "hi"] {
            let closeValues = Set(Self.allValues(close, language))
            let offValues = Set(Self.allValues(off, language))
            #expect(closeValues.isDisjoint(with: offValues), "\(language) 的「关闭」按钮和「已关闭」状态撞词：\(closeValues) / \(offValues)")
        }
    }

    @Test("设置里的「运行」分区在日语、韩语里不写成执行命令")
    func runSectionIsNotAnExecuteCommand() throws {
        let entries = try Self.loadCatalog().entries
        let entry = try #require(entries.first { $0.key == "运行" })
        #expect(Self.allValues(entry, "ja") == ["動作"], "日语「运行」分区应译作「動作」：\(Self.allValues(entry, "ja"))")
        #expect(Self.allValues(entry, "ko") == ["작동"], "韩语「运行」分区应译作「작동」：\(Self.allValues(entry, "ko"))")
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
