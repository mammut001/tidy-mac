import Foundation

// MARK: - 设置持久化

/// 设置存储。默认写 UserDefaults；测试可注入内存实现，避免用例之间互相污染。
protocol SettingsStoring: Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

struct UserDefaultsSettingsStore: SettingsStoring {
    private let key = "TidyMac.AppSettings.v1"

    func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return .default
        }
        return decoded
    }

    func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// 测试用。不写 UserDefaults，用例之间完全隔离。
final class InMemorySettingsStore: SettingsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings

    init(_ initial: AppSettings = .default) {
        value = initial
    }

    func load() -> AppSettings {
        lock.withLock { value }
    }

    func save(_ settings: AppSettings) {
        lock.withLock { value = settings }
    }
}
