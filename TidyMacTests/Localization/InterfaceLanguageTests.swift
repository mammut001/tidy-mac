import Foundation
import Testing
@testable import TidyMac

/// 界面语言选择与「旧版升级保持中文」的迁移。用独立的 UserDefaults 套件，不碰真实偏好。
@Suite("界面语言")
struct InterfaceLanguageTests {
    private func makeDefaults() -> (UserDefaults, String, () -> Void) {
        let name = "TidyMacTests.lang.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, name, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func upgradeFromChineseOnlyVersionKeepsChinese() {
        let (defaults, domain, cleanup) = makeDefaults()
        defer { cleanup() }
        defaults.set(Data([1]), forKey: InterfaceLanguage.legacySettingsKey)
        #expect(InterfaceLanguage.migrateFromChineseOnlyVersion(in: defaults, domain: domain))
        #expect(InterfaceLanguage.current(in: defaults, domain: domain) == .zhHans)
        // 只做一次：之后用户改成跟随系统，不会被再改回去。
        InterfaceLanguage.select(.system, in: defaults)
        #expect(!InterfaceLanguage.migrateFromChineseOnlyVersion(in: defaults, domain: domain))
        #expect(InterfaceLanguage.current(in: defaults, domain: domain) == .system)
    }

    @Test func freshInstallFollowsSystem() {
        let (defaults, domain, cleanup) = makeDefaults()
        defer { cleanup() }
        #expect(!InterfaceLanguage.migrateFromChineseOnlyVersion(in: defaults, domain: domain))
        #expect(InterfaceLanguage.current(in: defaults, domain: domain) == .system)
    }

    @Test func explicitChoiceIsNotOverridden() {
        let (defaults, domain, cleanup) = makeDefaults()
        defer { cleanup() }
        defaults.set(Data([1]), forKey: InterfaceLanguage.legacySettingsKey)
        InterfaceLanguage.select(.fr, in: defaults)
        #expect(!InterfaceLanguage.migrateFromChineseOnlyVersion(in: defaults, domain: domain))
        #expect(InterfaceLanguage.current(in: defaults, domain: domain) == .fr)
    }

    @Test("每种可选语言都真的编进了应用包")
    func everyChoiceIsShipped() {
        let shipped = Set(Bundle(for: AppModel.self).localizations)
        for language in InterfaceLanguage.allCases where language != .system {
            #expect(shipped.contains(language.rawValue), "\(language.rawValue) 没有编进应用包")
        }
    }

    @Test("启动时记下的语言不会因为后来改了设置而跟着变")
    func launchedLanguageIsRecordedOnce() {
        let (defaults, domain, cleanup) = makeDefaults()
        defer { cleanup() }
        InterfaceLanguage.select(.zhHans, in: defaults)
        InterfaceLanguage.recordLaunch(in: defaults, domain: domain)
        #expect(InterfaceLanguage.launched == .zhHans)

        // 设置里改成英文：界面要重启才变，所以「启动时的语言」必须还是中文。
        InterfaceLanguage.select(.en, in: defaults)
        #expect(InterfaceLanguage.current(in: defaults, domain: domain) == .en)
        #expect(InterfaceLanguage.launched == .zhHans, "设置页重建时不能把新选择当成启动时的语言")

        // 改回中文：和启动时一致，就不该再提示重启。
        InterfaceLanguage.select(.zhHans, in: defaults)
        #expect(InterfaceLanguage.launched == .zhHans)

        // 恢复成「没有偏好」的状态，避免影响同一进程里其它用例（也不去读真实偏好）。
        let (fresh, freshDomain, freshCleanup) = makeDefaults()
        defer { freshCleanup() }
        InterfaceLanguage.recordLaunch(in: fresh, domain: freshDomain)
        #expect(InterfaceLanguage.launched == .system)
    }
}
