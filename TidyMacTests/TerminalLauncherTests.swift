import Foundation
import Testing
@testable import TidyMac

/// 「在终端中运行」：只运行目录表里写死的命令；拿不到终端控制权时退回到复制 + 打开终端。
@MainActor
@Suite("在终端中运行官方命令")
struct TerminalLauncherTests {
    @Test func onlyCatalogCommandsAreAllowed() {
        #expect(TerminalLauncher.allowedCommands == [
            "xcrun simctl delete unavailable",
            "xcrun simctl --set testing delete all",
        ])
        var executed: [String] = []
        let outcome = TerminalLauncher.run("rm -rf ~", execute: { executed.append($0); return true }, fallback: { _ in })
        #expect(outcome == .refused)
        #expect(executed.isEmpty, "不在目录表里的命令一个字都不能交给终端")
        // 目录表命令加一点东西也不行（不拼接）。
        #expect(TerminalLauncher.run("xcrun simctl delete unavailable; rm -rf ~",
                                     execute: { _ in true }, fallback: { _ in }) == .refused)
    }

    @Test func runsAllowedCommandInTerminal() {
        var scripts: [String] = []
        let outcome = TerminalLauncher.run("xcrun simctl delete unavailable",
                                           execute: { scripts.append($0); return true }, fallback: { _ in })
        #expect(outcome == .ranInTerminal)
        #expect(scripts.count == 1)
        #expect(scripts[0].contains("tell application id \"com.apple.Terminal\""))
        #expect(scripts[0].contains("do script \"xcrun simctl delete unavailable\""))
    }

    @Test func fallsBackToCopyWhenTerminalCannotBeControlled() {
        var copied: [String] = []
        let outcome = TerminalLauncher.run("xcrun simctl --set testing delete all",
                                           execute: { _ in false }, fallback: { copied.append($0) })
        #expect(outcome == .copiedAndOpenedTerminal)
        #expect(copied == ["xcrun simctl --set testing delete all"])
    }

    @Test func appleScriptEscapesQuotesAndBackslashes() {
        let source = TerminalLauncher.appleScriptSource(for: #"echo "a\b""#)
        #expect(source.contains(#"do script "echo \"a\\b\"""#))
    }
}

@Suite("在终端中运行：权限与说明文字")
struct TerminalPermissionTests {
    private var entitlements: [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TidyMac/Resources/TidyMac.entitlements")
        return (try? PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)) as? [String: Any] ?? [:]
    }

    @Test("只允许控制「终端」，仍在沙盒、仍无网络权限")
    func appleEventsScopedToTerminal() {
        let e = entitlements
        #expect(e["com.apple.security.app-sandbox"] as? Bool == true)
        #expect(e["com.apple.security.temporary-exception.apple-events"] as? [String] == ["com.apple.Terminal"])
        #expect(!e.keys.contains { $0.hasPrefix("com.apple.security.network") })
    }

    @Test("系统授权弹窗的说明文字：六种语言都有，非中文的不含汉字", arguments: ["zh-Hans", "en", "fr", "ja", "ko", "hi"])
    func usageDescriptionIsLocalized(language: String) throws {
        let bundle = Bundle(for: AppModel.self)
        #expect(bundle.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") != nil)
        let path = try #require(bundle.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language))
        let table = try #require(NSDictionary(contentsOfFile: path) as? [String: String])
        let text = try #require(table["NSAppleEventsUsageDescription"])
        #expect(!text.isEmpty)
        if !["zh-Hans", "ja"].contains(language) { #expect(!LocalizationText.containsHan(text)) }
    }
}
