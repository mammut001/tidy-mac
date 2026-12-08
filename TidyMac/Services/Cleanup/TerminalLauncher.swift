import AppKit
import Foundation

/// 在「终端」里运行目录表给出的官方命令（例如 `xcrun simctl delete unavailable`）。
///
/// 沙盒应用不能自己执行这些命令，也不该假装能做到：交给终端运行，你能看到全过程和输出。
/// 规矩：
/// - 只运行目录表里写死的命令（`allowedCommands`），任何别的字符串都拒绝，不拼接、不带参数；
/// - 例外：Tidy Mac 自己生成的清理脚本——工作树（`runWorktreeCleanup`，删除前由 git 逐个核对）、
///   模拟器（`runSimulatorCleanup` 用 `xcrun simctl delete`，`runSimulatorErase` 用 `xcrun simctl erase`，开着的跳过）
///   和模拟器系统版本（`runSimulatorRuntimeCheck`，逐个问过才删）；
/// - 生成的脚本直接写在命令里交给终端（base64 编码，`inlineCommand`），不落到任何文件：
///   沙盒应用的临时目录在 ~/Library/Containers 里，macOS 的 App 数据保护不让「终端」读那里；
///   脚本的标准输入仍然是终端，需要回答 [y/N] 的脚本也能用；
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
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        guard !worktrees.isEmpty else { return .refused }
        return runGeneratedScript(WorktreeCleanupScript.make(worktrees, includePushed: includePushed),
                                  execute: execute, fallback: fallback)
    }

    /// 模拟器清理脚本（规则见 SimulatorCleanup）：每个设备用 `xcrun simctl delete` 删，开着的跳过。
    @MainActor
    static func runSimulatorCleanup(
        _ devices: [SimulatorDevice],
        includeTestClones: Bool,
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        guard !devices.isEmpty || includeTestClones else { return .refused }
        return runGeneratedScript(SimulatorCleanupScript.make(devices, includeTestClones: includeTestClones),
                                  execute: execute, fallback: fallback)
    }

    /// 抹掉模拟器内容（规则见 SimulatorCleanup）：`xcrun simctl erase`，设备保留，开着的跳过。
    @MainActor
    static func runSimulatorErase(
        _ devices: [SimulatorDevice],
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        let eligible = devices.filter { SimulatorScanner.isUDID($0.udid) && !$0.isBooted && !$0.isRemnant }
        guard !eligible.isEmpty else { return .refused }
        return runGeneratedScript(SimulatorCleanupScript.makeErase(eligible), execute: execute, fallback: fallback)
    }

    /// 检查没用的模拟器系统版本（规则见 SimulatorCleanup）：逐个问 [y/N]，默认不删。
    @MainActor
    static func runSimulatorRuntimeCheck(
        execute: @MainActor (String) -> Bool = executeAppleScript,
        fallback: @MainActor (String) -> Void = copyAndOpenTerminal
    ) -> Outcome {
        runGeneratedScript(SimulatorRuntimeScript.make(), execute: execute, fallback: fallback)
    }

    /// 把整段脚本放进一行命令：base64 编码后由 bash 解出来执行。不写任何文件，
    /// 只有 base64 字符放在单引号里，任何 shell（zsh、bash、fish）粘贴进去都一样；脚本的标准输入仍是终端。
    static func inlineCommand(for script: String) -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        return "/bin/bash -c 'eval \"$(printf %s \(encoded) | /usr/bin/base64 -D)\"'"
    }

    /// Tidy Mac 自己生成的脚本：直接写在命令里，在终端里用 bash 运行；拿不到终端控制权时复制同一行命令。
    @MainActor
    private static func runGeneratedScript(
        _ script: String,
        execute: @MainActor (String) -> Bool,
        fallback: @MainActor (String) -> Void
    ) -> Outcome {
        let command = inlineCommand(for: script)
        if execute(appleScriptSource(for: command)) { return .ranInTerminal }
        fallback(command)
        return .copiedAndOpenedTerminal
    }
}
