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

    private static let device = SimulatorDevice(udid: "00000001-AAAA-BBBB-CCCC-DDDDDDDDDDDD", name: "iPhone 18 Pro",
                                                runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1)

    /// 从内联命令里取出 base64 解码，得到原脚本。
    private static func decodedScript(_ command: String) -> String? {
        guard let start = command.range(of: "printf %s "), let end = command.range(of: " | /usr/bin/base64 -D") else { return nil }
        return Data(base64Encoded: String(command[start.upperBound..<end.lowerBound])).map { String(decoding: $0, as: UTF8.self) }
    }

    /// 终端读不到沙盒容器（App 数据保护）：生成的脚本直接写在命令里，命令里不能出现任何容器或临时文件路径。
    private static func expectInline(_ command: String, equals script: String) {
        #expect(!command.contains("/Library/Containers/"))
        #expect(!command.contains(NSTemporaryDirectory()))
        #expect(!command.contains(".sh"))
        #expect(command.hasPrefix("/bin/bash -c '"))
        #expect(decodedScript(command) == script)
    }

    @Test("生成的脚本内联交给终端（模拟器删除、抹掉、系统版本、工作树），不写文件")
    func generatedScriptsAreInline() {
        var scripts: [String] = []
        #expect(TerminalLauncher.runSimulatorCleanup([Self.device], includeTestClones: false,
                                                     execute: { scripts.append($0); return true }, fallback: { _ in }) == .ranInTerminal)
        #expect(TerminalLauncher.runSimulatorErase([Self.device],
                                                   execute: { scripts.append($0); return true }, fallback: { _ in }) == .ranInTerminal)
        #expect(TerminalLauncher.runSimulatorRuntimeCheck(execute: { scripts.append($0); return true }, fallback: { _ in }) == .ranInTerminal)
        #expect(scripts.count == 3)
        for source in scripts {
            #expect(source.contains("tell application id \"com.apple.Terminal\""))
            #expect(source.contains("/usr/bin/base64 -D"))
            #expect(!source.contains("/Library/Containers/"))
            #expect(!source.contains(NSTemporaryDirectory()))
        }
        let expected = [
            SimulatorCleanupScript.make([Self.device], includeTestClones: false),
            SimulatorCleanupScript.makeErase([Self.device]),
            SimulatorRuntimeScript.make(),
        ]
        for (index, script) in expected.enumerated() {
            let command = TerminalLauncher.inlineCommand(for: script)
            #expect(scripts[index] == TerminalLauncher.appleScriptSource(for: command))
            Self.expectInline(command, equals: script)
        }
    }

    @Test("拿不到终端控制权：复制的也是同一行内联命令")
    func fallbackCopiesInlineCommand() {
        var copied: [String] = []
        let outcome = TerminalLauncher.runSimulatorErase([Self.device], execute: { _ in false }, fallback: { copied.append($0) })
        #expect(outcome == .copiedAndOpenedTerminal)
        #expect(copied.count == 1)
        Self.expectInline(copied[0], equals: SimulatorCleanupScript.makeErase([Self.device]))
        copied = []
        _ = TerminalLauncher.runWorktreeCleanup([Worktree(repository: "/r", path: "/r/wt", branch: "b", isLocked: false, isMissing: false, size: 1, lastModified: Date())],
                                                execute: { _ in false }, fallback: { copied.append($0) })
        #expect(copied.count == 1)
        #expect(!copied[0].contains("/Library/Containers/"))
        #expect(Self.decodedScript(copied[0])?.contains("#!/bin/bash") == true)
    }

    @Test("抹掉：只有开着的或残留时什么都不交给终端")
    func eraseRefusesBootedAndRemnants() {
        let booted = SimulatorDevice(udid: Self.device.udid, name: "x", runtime: "", lastUsedAt: nil, isBooted: true, isOrphan: false, size: 1)
        let remnant = SimulatorDevice(udid: Self.device.udid, name: "", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 1)
        var executed = 0
        #expect(TerminalLauncher.runSimulatorErase([booted, remnant], execute: { _ in executed += 1; return true }, fallback: { _ in }) == .refused)
        #expect(executed == 0)
    }

    @Test("内联命令在 zsh 里真的能跑，脚本的标准输入仍然是终端（能回答 [y/N]）")
    func inlineCommandRunsInShell() throws {
        let script = "#!/bin/bash\nset -u\nprintf 'q? '\nread -r answer || answer=''\necho \"it's [$answer]\"\nexit 3\necho never\n"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", TerminalLauncher.inlineCommand(for: script)]
        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data("yes\n".utf8))
        try input.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(text == "q? it's [yes]\n")
        #expect(process.terminationStatus == 3)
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
