import AppKit
import Foundation

/// Tidy Mac 的界面语言。
///
/// macOS 的做法：应用自己的 `AppleLanguages` 偏好优先于系统语言，启动时读取一次，
/// 所以改语言要重新启动应用才生效。「跟随系统」就是把这个偏好删掉。
enum InterfaceLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en
    case fr
    case ja
    case ko
    case hi

    var id: String { rawValue }

    /// 选项里显示的名字：各语言用自己的写法（不随界面语言翻译，否则看不懂的人找不到自己的语言）。
    var nativeName: String {
        switch self {
        case .system: String(localized: "跟随系统", comment: "language picker: use the macOS language")
        case .zhHans: "简体中文" // l10n:data
        case .en: "English"
        case .fr: "Français"
        case .ja: "日本語" // l10n:data
        case .ko: "한국어"
        case .hi: "हिन्दी"
        }
    }

    static let preferenceKey = "AppleLanguages"
    /// 只做一次的迁移标记。
    static let migrationKey = "TidyMac.InterfaceLanguageMigration.v1"
    /// 旧版本（只有中文界面）写过的设置键：有它说明是从旧版升级上来的。
    static let legacySettingsKey = "TidyMac.AppSettings.v1"

    /// 当前选择（读应用自己的偏好，不读系统的）。
    static func current(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> InterfaceLanguage {
        guard let domain,
              let stored = defaults.persistentDomain(forName: domain)?[preferenceKey] as? [String],
              let first = stored.first
        else { return .system }
        return InterfaceLanguage(rawValue: first) ?? .system
    }

    /// 本次启动实际生效的选择。
    ///
    /// 设置里换语言后 `current()` 立刻读到新值，但界面要重启才变；两者比较才知道要不要提示重启。
    /// 必须在 `App.init` 里、`migrateFromChineseOnlyVersion` 之后读一次：
    /// 做成 lazy static 的话，第一次访问可能已经晚于用户改设置，会把新值当成「启动时的值」。
    private(set) nonisolated(unsafe) static var launched: InterfaceLanguage = .system

    /// 记录本次启动的语言（只在 App 初始化时调用一次）。
    static func recordLaunch(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) {
        launched = current(in: defaults, domain: domain)
    }

    /// 保存选择；下次启动生效。
    static func select(_ language: InterfaceLanguage, in defaults: UserDefaults = .standard) {
        if language == .system {
            defaults.removeObject(forKey: preferenceKey)
        } else {
            defaults.set([language.rawValue], forKey: preferenceKey)
        }
    }

    /// 从只有中文界面的旧版本升级时，保持中文，不因为系统是英文就突然换语言。
    ///
    /// 只做一次；新安装（没有旧设置）或用户已经自己选过语言的不动。
    /// 必须在任何界面文字被读取之前调用（App 初始化的最开头），本次启动就能生效。
    @discardableResult
    static func migrateFromChineseOnlyVersion(
        in defaults: UserDefaults = .standard,
        domain: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        guard !defaults.bool(forKey: migrationKey) else { return false }
        defaults.set(true, forKey: migrationKey)
        let upgraded = defaults.object(forKey: legacySettingsKey) != nil
        // 只看应用自己的偏好：`object(forKey:)` 会读到系统全局的语言列表，永远非空。
        let alreadyChosen = domain.flatMap { defaults.persistentDomain(forName: $0)?[preferenceKey] } != nil
        guard upgraded, !alreadyChosen else { return false }
        defaults.set([InterfaceLanguage.zhHans.rawValue], forKey: preferenceKey)
        return true
    }

    /// 重新启动 Tidy Mac（换语言后用）。先启动新实例，再退出自己。
    /// 正在整理或清理时不重新启动，只说明原因：文件可能移到一半，退出还会被拦下，留下两个 Tidy Mac。
    @MainActor
    static func relaunch(isBusy: Bool = UpdateController.isAppBusy(),
                         warn: @MainActor () -> Void = { presentBusyAlert() },
                         open: () -> Void = openNewInstance) {
        if isBusy { warn() } else { open() }
    }

    @MainActor
    private static func presentBusyAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "现在还不能重新启动")
        alert.informativeText = String(localized: "Tidy Mac 正在扫描、整理或清理。等它结束后再点「立即重新启动」。")
        alert.addButton(withTitle: String(localized: "好"))
        alert.runModal()
    }

    private static func openNewInstance() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [SingleInstance.relaunchArgument]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
