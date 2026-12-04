import Foundation

/// UserDefaults-backed persistence for non-secret `AppSettings`.
final class SettingsStore: SettingsStoring, @unchecked Sendable {
    private static let storageKey = "com.shawn.voiceinput.app_settings"

    private let userDefaults: UserDefaults
    private let lock = NSLock()

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func load() -> AppSettings {
        lock.lock()
        defer { lock.unlock() }

        guard let data = userDefaults.data(forKey: Self.storageKey) else {
            return .default
        }
        do {
            return try JSONDecoder().decode(AppSettings.self, from: data)
        } catch {
            return .default
        }
    }

    func save(_ settings: AppSettings) {
        lock.lock()
        defer { lock.unlock() }

        guard let data = try? JSONEncoder().encode(settings) else {
            return
        }
        userDefaults.set(data, forKey: Self.storageKey)
    }
}
