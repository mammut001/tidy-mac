import AppKit

/// 记着「哪些清理模型正在动文件」，退出应用前问一下。
///
/// 批量清理要几分钟；中途退出，后面还没动的会留着，已经动过的虽然有逐项写下的记录，
/// 但正在处理的那一项可能只做了一半。所以清理还没结束时，退出请求先挡下并说明原因。
@MainActor
enum CleanupActivity {
    /// 每个探针返回 nil 表示模型已经释放，会被清掉。
    private static var probes: [@MainActor () -> Bool?] = []

    /// 登记一个会清理文件的模型；`isBusy` 在它清理期间返回 true。模型只被弱引用。
    static func register<Model: AnyObject>(_ model: Model, isBusy: @escaping @MainActor (Model) -> Bool) {
        probes.append { [weak model] in model.map(isBusy) }
    }

    /// 现在有没有清理在进行。
    static var isBusy: Bool {
        probes = probes.filter { $0() != nil }
        return probes.contains { $0() == true }
    }

    /// 退出请求的答复：清理在进行就取消退出，并通过 `warn` 告诉用户。
    static func terminateReply(isBusy: Bool = CleanupActivity.isBusy,
                               warn: @MainActor () -> Void = CleanupActivity.presentQuitBlockedAlert) -> NSApplication.TerminateReply {
        guard isBusy else { return .terminateNow }
        warn()
        return .terminateCancel
    }

    static func presentQuitBlockedAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "整理、恢复或清理还没结束")
        alert.informativeText = String(localized: "请等整理、恢复或清理结束后再退出 Tidy Mac。现在退出，正在处理的那一项可能只做了一半。")
        alert.addButton(withTitle: String(localized: "好"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
