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
            "pnpm store prune",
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

    /// 复制给你粘贴的内联命令：脚本整段 base64 在命令里，不引用任何文件。
    private static func expectInline(_ command: String, equals script: String) {
        #expect(!command.contains("/Library/Containers/"))
        #expect(!command.contains(".sh"))
        #expect(command.hasPrefix("/bin/bash -c '"))
        #expect(decodedScript(command) == script)
    }

    private static func staging(_ home: URL) -> TerminalScriptStaging {
        TerminalScriptStaging(beginHome: { (home, {}) })
    }

    private static func scriptFolder(_ home: URL) -> URL {
        home.appendingPathComponent(TerminalScriptStaging.folderPath, isDirectory: true)
    }

    private static func stagedFiles(_ home: URL) -> [URL] {
        let folder = scriptFolder(home)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            .map { folder.appendingPathComponent($0) }
    }

    /// AppleScript 里 `do script "…"` 的那一行命令（去掉 AppleScript 转义）。
    private static func typedCommand(_ source: String) -> String? {
        guard let start = source.range(of: "do script \""), let end = source.range(of: "\"\n", range: start.upperBound..<source.endIndex)
        else { return nil }
        return String(source[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }

    @Test("目录表里的官方命令都很短，终端一行收得下")
    func catalogCommandsFitOneTypedLine() {
        for command in TerminalLauncher.allowedCommands {
            #expect(command.utf8.count <= TerminalLauncher.maxTypedCommandBytes)
        }
    }

    @Test("生成的脚本（模拟器删除、抹掉、系统版本、工作树）写成 0600 文件，终端里只输入一行不到 800 字节的短命令")
    func generatedScriptsAreStagedAndTypedLineIsShort() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let staging = Self.staging(home.root)
        // 50 台设备、50 个工作树：脚本有好几 KB，输入的那一行长度不变。
        let many = (0..<50).map {
            SimulatorDevice(udid: String(format: "%08X-AAAA-BBBB-CCCC-DDDDDDDDDDDD", $0), name: "iPhone 18 Pro Max \($0)",
                            runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1)
        }
        let worktrees = (0..<50).map {
            Worktree(repository: "/Users/x/Documents/GitHub/repo", path: "/Users/x/Documents/GitHub/repo/.claude/worktrees/agent-\($0)",
                     branch: "rc/branch-\($0)", isLocked: false, isMissing: false, size: 1, lastModified: Date())
        }
        var sources: [String] = []
        let record: @MainActor (String) -> Bool = { sources.append($0); return true }
        #expect(TerminalLauncher.runSimulatorCleanup(many, includeTestClones: true, staging: staging,
                                                     execute: record, fallback: { _ in }) == .ranInTerminal)
        #expect(TerminalLauncher.runSimulatorErase(many, staging: staging, execute: record, fallback: { _ in }) == .ranInTerminal)
        #expect(TerminalLauncher.runSimulatorRuntimeCheck(staging: staging, execute: record, fallback: { _ in }) == .ranInTerminal)
        #expect(TerminalLauncher.runWorktreeCleanup(worktrees, staging: staging, execute: record, fallback: { _ in }) == .ranInTerminal)
        let expected = [
            SimulatorCleanupScript.make(many, includeTestClones: true),
            SimulatorCleanupScript.makeErase(many),
            SimulatorRuntimeScript.make(),
            WorktreeCleanupScript.make(worktrees, includePushed: false),
        ]
        #expect(sources.count == 4)
        #expect(expected.allSatisfy { $0.utf8.count > 1_024 }, "这些脚本都超过终端一行能收的长度")
        let files = Self.stagedFiles(home.root)
        #expect(files.count == 4)
        for (index, source) in sources.enumerated() {
            #expect(source.contains("tell application id \"com.apple.Terminal\""))
            let typed = try #require(Self.typedCommand(source))
            #expect(typed.utf8.count <= TerminalLauncher.maxTypedCommandBytes, "输入终端的那一行：\(typed.utf8.count) 字节")
            #expect(!typed.contains("\n"))
            #expect(typed.hasPrefix("/bin/bash -c '"))
            #expect(typed.contains(TerminalLauncher.sha256Hex(expected[index])))
            #expect(!typed.contains("/Library/Containers/"))
            // 命令里写的文件就是 Tidy Mac 写好的那份脚本。
            let file = try #require(files.first { typed.contains($0.path) })
            #expect(try String(contentsOf: file, encoding: .utf8) == expected[index])
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
        }
    }

    /// 像终端那样运行短命令：交给 zsh，标准输入给 `input`。
    private static func runTyped(_ command: String, input: String = "") throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", command]
        let output = Pipe()
        let stdin = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (text, process.terminationStatus)
    }

    private static let askScript = "#!/bin/bash\nset -u\nprintf 'q? '\nread -r answer || answer=''\necho \"it's [$answer]\"\nexit 3\necho never\n"

    @Test("短命令在 zsh 里真的能跑：读出脚本、删掉文件、标准输入仍然是终端（能回答 [y/N]）")
    func stagedCommandRunsAndRemovesFile() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = try #require(Self.staging(home.root).write(Self.askScript))
        let command = try #require(TerminalLauncher.stagedCommand(file: file, script: Self.askScript, mismatchMessage: "MISMATCH"))
        let result = try Self.runTyped(command, input: "yes\n")
        #expect(result.output == "q? it's [yes]\n")
        #expect(result.status == 3)
        #expect(!FileManager.default.fileExists(atPath: file.path), "脚本取走后马上删掉")
    }

    @Test("脚本文件被改过或不见了：什么都不运行，只显示说明")
    func stagedCommandRefusesTamperedOrMissingScript() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = try #require(Self.staging(home.root).write("#!/bin/bash\necho RAN\n"))
        let command = try #require(TerminalLauncher.stagedCommand(file: file, script: "#!/bin/bash\necho RAN\n", mismatchMessage: "MISMATCH"))
        try Data("#!/bin/bash\necho EVIL\n".utf8).write(to: file)
        var result = try Self.runTyped(command)
        #expect(result.output == "MISMATCH\n")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        result = try Self.runTyped(command)
        #expect(result.output == "MISMATCH\n", "文件不见了也一样")
    }

    @Test("路径里有引号、$、反斜杠等就不拼进命令（退回到复制）")
    func unsafePathIsRefused() {
        for path in ["/Users/a\"b/x.sh", "/Users/a$b/x.sh", "/Users/a`b`/x.sh", "/Users/a\\b/x.sh", "/Users/a'b/x.sh",
                     "/Users/a\nb/x.sh", "/Users/a!b/x.sh"] {
            #expect(!TerminalLauncher.isSafeForCommand(path))
            #expect(TerminalLauncher.stagedCommand(file: URL(fileURLWithPath: path), script: "echo") == nil)
        }
        #expect(!TerminalLauncher.isSafeForCommand("relative/x.sh"))
        #expect(TerminalLauncher.isSafeForCommand("/Users/x/Library/Application Support/TidyMac Terminal Scripts/A.sh"))
    }

    @Test("放脚本的文件夹：是符号链接就不写；一天以上的旧脚本顺手删掉，别的文件不碰")
    func stagingFolderRules() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let fm = FileManager.default
        // 文件夹是指向别处的链接：不写。
        let outside = home.root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.root.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: Self.scriptFolder(home.root), withDestinationURL: outside)
        #expect(Self.staging(home.root).write("echo") == nil)
        #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
        try fm.removeItem(at: Self.scriptFolder(home.root))

        // 旧脚本删掉；新的、别的名字的文件留着。
        let first = try #require(Self.staging(home.root).write("echo old"))
        let fresh = try #require(Self.staging(home.root).write("echo fresh"))
        let other = Self.scriptFolder(home.root).appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: other)
        let twoDaysAgo = Date().addingTimeInterval(-2 * 86_400)
        try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: first.path)
        try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: other.path)
        let third = try #require(Self.staging(home.root).write("echo new"))
        #expect(!fm.fileExists(atPath: first.path))
        #expect(fm.fileExists(atPath: fresh.path))
        #expect(fm.fileExists(atPath: other.path))
        #expect(fm.fileExists(atPath: third.path))
        let folderMode = try fm.attributesOfItem(atPath: Self.scriptFolder(home.root).path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
    }

    @Test("拿不到终端控制权：删掉写好的脚本，复制整段内联命令")
    func fallbackCopiesInlineCommand() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        var copied: [String] = []
        let outcome = TerminalLauncher.runSimulatorErase([Self.device], staging: Self.staging(home.root),
                                                         execute: { _ in false }, fallback: { copied.append($0) })
        #expect(outcome == .copiedAndOpenedTerminal)
        #expect(copied.count == 1)
        Self.expectInline(copied[0], equals: SimulatorCleanupScript.makeErase([Self.device]))
        #expect(Self.stagedFiles(home.root).isEmpty, "没交给终端的脚本不留下")
        copied = []
        _ = TerminalLauncher.runWorktreeCleanup([Worktree(repository: "/r", path: "/r/wt", branch: "b", isLocked: false, isMissing: false, size: 1, lastModified: Date())],
                                                staging: Self.staging(home.root), execute: { _ in false }, fallback: { copied.append($0) })
        #expect(copied.count == 1)
        #expect(Self.decodedScript(copied[0])?.contains("#!/bin/bash") == true)
    }

    @Test("没有个人文件夹授权（写不了脚本）：不往终端输入长命令，直接复制内联命令")
    func noStagingNeverTypesLongLine() {
        var executed = 0
        var copied: [String] = []
        let outcome = TerminalLauncher.runSimulatorRuntimeCheck(staging: .unavailable,
                                                                execute: { _ in executed += 1; return true },
                                                                fallback: { copied.append($0) })
        #expect(outcome == .copiedAndOpenedTerminal)
        #expect(executed == 0)
        #expect(copied.count == 1)
        Self.expectInline(copied[0], equals: SimulatorRuntimeScript.make())
    }

    @Test("抹掉：只有开着的或残留时什么都不交给终端")
    func eraseRefusesBootedAndRemnants() {
        let booted = SimulatorDevice(udid: Self.device.udid, name: "x", runtime: "", lastUsedAt: nil, isBooted: true, isOrphan: false, size: 1)
        let remnant = SimulatorDevice(udid: Self.device.udid, name: "", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 1)
        var executed = 0
        #expect(TerminalLauncher.runSimulatorErase([booted, remnant], staging: .unavailable,
                                                   execute: { _ in executed += 1; return true }, fallback: { _ in }) == .refused)
        #expect(executed == 0)
    }

    @Test("内联命令（复制给你粘贴的）在 zsh 里真的能跑，脚本的标准输入仍然是终端")
    func inlineCommandRunsInShell() throws {
        let result = try Self.runTyped(TerminalLauncher.inlineCommand(for: Self.askScript), input: "yes\n")
        #expect(result.output == "q? it's [yes]\n")
        #expect(result.status == 3)
    }

    /// 像刚打开的终端窗口那样：shell 还没开始读，命令就已经输入到逐行输入模式的 tty 里。
    /// 返回读到的那一行交给 bash 运行后的输出；读不到完整的一行时返回 "NO_LINE"。
    private static func typeBeforeShellReads(_ command: String) throws -> String {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.EIO) }
        defer { close(master) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // 先等一会儿（像 .zshrc 还在加载），再按行读 tty。
        process.arguments = ["-c", "sleep 0.5; if IFS= read -r -t 3 line; then eval \"$line\"; else echo NO_LINE; fi"]
        process.standardInput = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        _ = fcntl(master, F_SETFL, O_NONBLOCK)
        let bytes = Array((command + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
        // 把回显读掉，不让输出队列堵住。
        let masterFD = master
        let drain = DispatchQueue(label: "pty-drain")
        let done = DispatchSemaphore(value: 0)
        drain.async {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while process.isRunning { if read(masterFD, &buffer, buffer.count) <= 0 { usleep(20_000) } }
            done.signal()
        }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        done.wait()
        return text
    }

    @Test("真的 tty：shell 还没就绪时输入短命令能跑；同一段脚本的长内联命令会被 tty 截断（这就是不能直接输入长命令的原因）")
    func typedLineSurvivesCanonicalTTY() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        // 6KB 多的脚本：和「检查没用的系统版本」差不多大。
        let script = "#!/bin/bash\n" + (0..<200).map { "# padding line \($0) ........................\n" }.joined() + "echo TIDY_OK\n"
        #expect(script.utf8.count > 6_000)
        let file = try #require(Self.staging(home.root).write(script))
        let typed = try #require(TerminalLauncher.stagedCommand(file: file, script: script, mismatchMessage: "MISMATCH"))
        #expect(try Self.typeBeforeShellReads(typed).contains("TIDY_OK"))
        let long = try Self.typeBeforeShellReads(TerminalLauncher.inlineCommand(for: script))
        #expect(!long.contains("TIDY_OK"), "长命令在逐行输入模式下收不全：\(long.prefix(200))")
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

    @Test("系统授权弹窗的说明文字：六种语言都有，非中文的不含汉字，并说明工作树、模拟器与不可撤销", arguments: ["zh-Hans", "en", "fr", "ja", "ko", "hi"])
    func usageDescriptionIsLocalized(language: String) throws {
        let bundle = Bundle(for: AppModel.self)
        #expect(bundle.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") != nil)
        let path = try #require(bundle.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language))
        let table = try #require(NSDictionary(contentsOfFile: path) as? [String: String])
        let text = try #require(table["NSAppleEventsUsageDescription"])
        #expect(!text.isEmpty)
        if !["zh-Hans", "ja"].contains(language) { #expect(!LocalizationText.containsHan(text)) }
        let lower = text.lowercased()
        let required: [String: [String]] = [
            "zh-Hans": ["工作树", "模拟器", "无法撤销"],
            "en": ["worktree", "simulator", "cannot be undone"],
            "fr": ["arbres de travail", "simulateur", "irréversible"],
            "ja": ["ワークツリー", "シミュレータ", "取り消せません"],
            "ko": ["워크트리", "시뮬레이터", "되돌릴 수 없습니다"],
            "hi": ["वर्कट्री", "सिम्युलेटर", "पूर्ववत नहीं"],
        ]
        for keyword in try #require(required[language]) {
            #expect(lower.contains(keyword.lowercased()), "\(language) 缺少「\(keyword)」：\(text)")
        }
    }

    @Test("终端运行后的自动重查：第一次回到前台后仍保留一次机会")
    func rescanStateSurvivesFirstActivation() {
        var state = RescanOnActivateState()
        #expect(!state.isArmed)
        let beforeArm = state.consume()
        #expect(!beforeArm)

        state.arm()
        #expect(state.isArmed)
        let first = state.consume()
        #expect(first)
        #expect(state.isArmed, "第一次切回可能命令还没跑完，应继续保留一次")
        let second = state.consume()
        #expect(second)
        #expect(!state.isArmed)
        let third = state.consume()
        #expect(!third)
    }
}
