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
}
