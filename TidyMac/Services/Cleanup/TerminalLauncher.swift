import AppKit
import CryptoKit
import Foundation

/// 在「终端」里运行目录表给出的官方命令（例如 `xcrun simctl delete unavailable`）。
///
/// 沙盒应用不能自己执行这些命令，也不该假装能做到：交给终端运行，你能看到全过程和输出。
/// 规矩：
/// - 只运行目录表里写死的命令（`allowedCommands`），任何别的字符串都拒绝，不拼接、不带参数；
/// - 例外：Tidy Mac 自己生成的清理脚本——工作树（`runWorktreeCleanup`，删除前由 git 逐个核对）、
///   模拟器（`runSimulatorCleanup` 用 `xcrun simctl delete`，`runSimulatorErase` 用 `xcrun simctl erase`，开着的跳过）
///   和模拟器系统版本（`runSimulatorRuntimeCheck`，逐个问过才删）；
/// - 交给终端「输入」的那一行命令必须很短（`maxTypedCommandBytes`）：新开的终端窗口里 shell 还没启动好时，
///   终端处在逐行输入模式，macOS 一行最多收约 1KB，多出来的（包括回车）直接丢掉，命令根本跑不起来；
/// - 所以生成的脚本先写成文件（`TerminalScriptStaging`）：个人文件夹授权下的
///   ~/Library/Application Support/TidyMac Terminal Scripts/<UUID>.sh，权限 0600。不能放沙盒的临时目录：
///   那在 ~/Library/Containers 里，macOS 的 App 数据保护不让「终端」读。终端里只输入一行短命令（`stagedCommand`）：
///   读出脚本、立刻删掉文件、核对 SHA-256 和 Tidy Mac 写进去的一致才运行，不一致就什么都不做；
///   脚本的标准输入仍然是终端，需要回答 [y/N] 的脚本也能用；一天以上没被取走的脚本文件下次顺手删掉；
/// - 写不了文件（没有个人文件夹授权）或拿不到终端控制权：复制整段内联命令（`inlineCommand`，base64）并打开终端，
///   你在已经出现提示符的窗口里粘贴（这时 shell 不受 1KB 的限制）；
/// - 调用方必须先让你确认；
/// - 第一次会弹出系统的「允许 Tidy Mac 控制终端」，拒绝也没关系：退回到「复制命令 + 打开终端」。
enum TerminalLauncher {
    static let terminalBundleID = "com.apple.Terminal"

    enum Outcome: Equatable, Sendable {
        /// 已在终端的新窗口里运行。
        case ranInTerminal
        /// 没能控制终端（你拒绝了授权或出错）：命令已复制，终端已打开，粘贴回车即可。
        case copiedAndOpenedTerminal
        /// 不在目录表里的命令：什么都不做。
        case refused
    }

    /// 目录表里所有「只给建议」项的命令。
    static var allowedCommands: Set<String> {
        Set(DevTargetCatalog.all.compactMap { target in
            if case let .advisory(command) = target.handling { return command }
            return nil
        })
    }

    static func isAllowed(_ command: String) -> Bool {
        allowedCommands.contains(command)
    }

    /// 交给终端执行的 AppleScript。命令按 AppleScript 字符串规则转义。
    static func appleScriptSource(for command: String) -> String {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        tell application id "\(terminalBundleID)"
            activate
            do script "\(escaped)"
        end tell
        """ // l10n:data
    }

    @MainActor
    static func run(
        _ command: String,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        guard isAllowed(command) else { return .refused }
        if execute(appleScriptSource(for: command)) { return .ranInTerminal }
        fallback(command)
        return .copiedAndOpenedTerminal
    }

    @MainActor
    static func executeAppleScript(_ source: String) -> Bool {
        guard let script = NSAppleScript(source: source) else { return false }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        return error == nil
    }

    @MainActor
    static func copyAndOpenTerminal(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalBundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// 工作树清理脚本（规则见 WorktreeScanner），在终端里运行。
    @MainActor
    static func runWorktreeCleanup(
        _ worktrees: [Worktree],
        includePushed: Bool = false,
        staging: TerminalScriptStaging,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        guard !worktrees.isEmpty else { return .refused }
        return runGeneratedScript(WorktreeCleanupScript.make(worktrees, includePushed: includePushed),
                                  staging: staging, execute: execute, fallback: fallback)
    }

    /// 模拟器清理脚本（规则见 SimulatorCleanup）：每个设备用 `xcrun simctl delete` 删，开着的跳过。
    @MainActor
    static func runSimulatorCleanup(
        _ devices: [SimulatorDevice],
        includeTestClones: Bool,
        staging: TerminalScriptStaging,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        guard !devices.isEmpty || includeTestClones else { return .refused }
        return runGeneratedScript(SimulatorCleanupScript.make(devices, includeTestClones: includeTestClones),
                                  staging: staging, execute: execute, fallback: fallback)
    }

    /// 抹掉模拟器内容（规则见 SimulatorCleanup）：`xcrun simctl erase`，设备保留，开着的跳过。
    @MainActor
    static func runSimulatorErase(
        _ devices: [SimulatorDevice],
        staging: TerminalScriptStaging,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        let eligible = devices.filter { SimulatorScanner.isUDID($0.udid) && !$0.isBooted && !$0.isRemnant }
        guard !eligible.isEmpty else { return .refused }
        return runGeneratedScript(SimulatorCleanupScript.makeErase(eligible), staging: staging,
                                  execute: execute, fallback: fallback)
    }

    /// 检查没用的模拟器系统版本（规则见 SimulatorCleanup）：逐个问 [y/N]，默认不删。
    @MainActor
    static func runSimulatorRuntimeCheck(
        staging: TerminalScriptStaging,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        runGeneratedScript(SimulatorRuntimeScript.make(), staging: staging, execute: execute, fallback: fallback)
    }

    /// 交给终端输入的一行命令最多这么多字节（macOS 逐行输入模式一行约 1KB，留出余量）。
    static let maxTypedCommandBytes = 800

    /// 把整段脚本放进一行命令：base64 编码后由 bash 解出来执行。只用于复制给你粘贴（这时 shell 已经就绪），
    /// 只有 base64 字符放在单引号里，任何 shell（zsh、bash、fish）粘贴进去都一样；脚本的标准输入仍是终端。
    static func inlineCommand(for script: String) -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        return "/bin/bash -c 'eval \"$(printf %s \(encoded) | /usr/bin/base64 -D)\"'"
    }

    /// 脚本找不到或被改动过时终端里显示的话。
    static var stagedScriptMismatchMessage: String {
        String(localized: "Tidy Mac 写好的脚本找不到了，或者被改动过，什么都没做。请回到 Tidy Mac 重新运行。")
    }

    static func sha256Hex(_ script: String) -> String {
        SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 路径能不能原样放进命令（单引号里的双引号）：不能有引号、$、反引号、反斜杠、! 和控制字符。
    static func isSafeForCommand(_ path: String) -> Bool {
        path.hasPrefix("/") && path.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !"\"'$`\\!".unicodeScalars.contains(scalar)
        }
    }

    /// 终端里输入的短命令：读出脚本文件、马上删掉、核对 SHA-256，一致才用 bash 运行；
    /// 文件不见了或内容不一致就只显示一句说明。命令超过 `maxTypedCommandBytes` 或路径不安全时返回 nil。
    static func stagedCommand(file: URL, script: String, mismatchMessage: String = stagedScriptMismatchMessage) -> String? {
        let path = file.path
        guard isSafeForCommand(path) else { return nil }
        let digest = sha256Hex(script)
        let message = Data(mismatchMessage.utf8).base64EncodedString()
        let command = "/bin/bash -c 'f=\"\(path)\"; s=$(/bin/cat -- \"$f\" 2>/dev/null; echo .); /bin/rm -f -- \"$f\"; s=${s%.}; "
            + "if [ \"$(printf %s \"$s\" | /usr/bin/shasum -a 256 | /usr/bin/cut -c1-64)\" = \(digest) ]; then eval \"$s\"; "
            + "else printf %s \(message) | /usr/bin/base64 -D; echo; fi'"
        return command.utf8.count <= maxTypedCommandBytes ? command : nil
    }

    /// Tidy Mac 自己生成的脚本：写成文件，终端里只输入一行短命令；
    /// 写不了文件或拿不到终端控制权时，删掉文件，复制整段内联命令并打开终端。
    @MainActor
    private static func runGeneratedScript(
        _ script: String,
        staging: TerminalScriptStaging,
        execute: @MainActor (String) -> Bool,
        fallback: @MainActor (String) -> Void
    ) -> Outcome {
        if let file = staging.write(script) {
            if let typed = stagedCommand(file: file, script: script), execute(appleScriptSource(for: typed)) {
                return .ranInTerminal
            }
            staging.remove(file)
        }
        fallback(inlineCommand(for: script))
        return .copiedAndOpenedTerminal
    }
}

/// 终端运行命令后，应用不知道命令何时结束；保留两次回到前台自动重查的机会，
/// 避免用户中途切回 Tidy Mac 看一眼就把唯一一次自动重查用掉了。
struct RescanOnActivateState: Equatable, Sendable {
    static let defaultActivations = 2
    private(set) var remainingActivations = 0

    var isArmed: Bool { remainingActivations > 0 }

    mutating func arm(activations: Int = defaultActivations) {
        remainingActivations = max(0, activations)
    }

    mutating func consume() -> Bool {
        guard remainingActivations > 0 else { return false }
        remainingActivations -= 1
        return true
    }
}

/// 生成的脚本放在哪里（规矩见 TerminalLauncher）：个人文件夹授权下、沙盒容器外面，「终端」读得到的地方。
struct TerminalScriptStaging: Sendable {
    /// 相对个人文件夹。
    static let folderPath = "Library/Application Support/TidyMac Terminal Scripts" // l10n:data
    /// 超过这么久没被终端取走的脚本，下次写的时候删掉。
    static let staleAge: TimeInterval = 86_400

    let beginHome: @Sendable () -> (url: URL, end: @Sendable () -> Void)?

    init(beginHome: @escaping @Sendable () -> (url: URL, end: @Sendable () -> Void)?) {
        self.beginHome = beginHome
    }

    init(access: any DevRootAccessing) {
        self.init(beginHome: { access.beginHome() })
    }

    /// 没有个人文件夹授权：写不了文件，只能复制命令。
    static let unavailable = TerminalScriptStaging(beginHome: { nil })

    static func isScriptName(_ name: String) -> Bool {
        name.hasSuffix(".sh") && SimulatorScanner.isUDID(String(name.dropLast(3)))
    }

    /// 写好脚本（0600），返回文件；没有授权、文件夹不是真文件夹（例如符号链接）或写失败时返回 nil。
    func write(_ script: String, now: Date = Date()) -> URL? {
        guard let home = beginHome() else { return nil }
        defer { home.end() }
        let fm = FileManager.default
        let folder = home.url.appendingPathComponent(Self.folderPath, isDirectory: true)
        if (try? FileInspection.fileType(at: folder)) == nil {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard DevCacheScanner.isRealDirectoryPath(folder, under: home.url) else { return nil }
        removeStale(in: folder, now: now)
        let file = folder.appendingPathComponent(UUID().uuidString + ".sh")
        guard fm.createFile(atPath: file.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        return file
    }

    /// 没交给终端的脚本马上删掉。
    func remove(_ file: URL) {
        guard Self.isScriptName(file.lastPathComponent), let home = beginHome() else { return }
        defer { home.end() }
        let folder = home.url.appendingPathComponent(Self.folderPath, isDirectory: true)
        guard file.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path,
              (try? FileInspection.fileType(at: file)) == .regular else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// 只删这个文件夹里自己起名的（<UUID>.sh）、普通文件、一天以上没动过的。
    private func removeStale(in folder: URL, now: Date) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where Self.isScriptName(name) {
            let file = folder.appendingPathComponent(name)
            guard (try? FileInspection.fileType(at: file)) == .regular,
                  let modified = (try? fm.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > Self.staleAge else { continue }
            try? fm.removeItem(at: file)
        }
    }
}
