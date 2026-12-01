import Foundation

enum PreferencesMigration {
    static func migrateIfNeeded(bundleIdentifier: String? = Bundle.main.bundleIdentifier,
                                defaults: UserDefaults = .standard,
                                legacyDomain: String = "com.liteedit.app") {
        let sentinel = "Lidelle.MigratedFromLiteEdit"
        guard bundleIdentifier == "com.lidelle.app", defaults.object(forKey: sentinel) == nil,
              let legacy = defaults.persistentDomain(forName: legacyDomain) else { return }

        for (key, value) in legacy where key != sentinel && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: sentinel)
    }
}
