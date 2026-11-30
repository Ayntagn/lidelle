import Foundation

package enum ModuleID: String, CaseIterable, Sendable {
    case sourceControl
    case search
    case languageSupport
    case markdownPreview
}

package enum AppAppearanceMode: String, CaseIterable, Sendable {
    case system, light, dark
}

@MainActor
package final class ModuleSettingsStore {
    package enum Change: Equatable, Sendable {
        case enabled(ModuleID, Bool)
        case inlayHints
        case goplsPath
        case appearanceMode
    }

    private let defaults: UserDefaults
    let events: EventBus
    // Keep existing Go preferences when upgrading from Phase 4.
    private static let inlayHintsKey = "LiteEdit.Go.InlayHints"
    package static let goplsPathKey = "LiteEdit.goplsPath"
    private static let appearanceModeKey = "LiteEdit.AppearanceMode"

    package init(defaults: UserDefaults = .standard, events: EventBus? = nil) {
        self.defaults = defaults
        self.events = events ?? EventBus()
    }

    package func isEnabled(_ module: ModuleID) -> Bool {
        defaults.object(forKey: key(for: module)) as? Bool ?? true
    }

    package var appearanceMode: AppAppearanceMode {
        get { defaults.string(forKey: Self.appearanceModeKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system }
        set {
            guard newValue != appearanceMode else { return }
            defaults.set(newValue.rawValue, forKey: Self.appearanceModeKey)
            events.emit(.moduleSettingsChanged(.appearanceMode))
        }
    }

    package func setEnabled(_ enabled: Bool, for module: ModuleID) {
        guard enabled != isEnabled(module) else { return }
        defaults.set(enabled, forKey: key(for: module))
        events.emit(.moduleSettingsChanged(.enabled(module, enabled)))
    }

    package var inlayHintsEnabled: Bool {
        get { defaults.object(forKey: Self.inlayHintsKey) as? Bool ?? true }
        set {
            guard newValue != inlayHintsEnabled else { return }
            defaults.set(newValue, forKey: Self.inlayHintsKey)
            events.emit(.moduleSettingsChanged(.inlayHints))
        }
    }

    package var goplsPath: String? {
        get { defaults.string(forKey: Self.goplsPathKey) }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = trimmed?.isEmpty == false ? trimmed : nil
            guard path != goplsPath else { return }
            defaults.set(path, forKey: Self.goplsPathKey)
            events.emit(.moduleSettingsChanged(.goplsPath))
        }
    }

    private func key(for module: ModuleID) -> String {
        "LiteEdit.Module.\(module.rawValue).Enabled"
    }
}
