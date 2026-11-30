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

package enum GlassSurfaceMode: String, CaseIterable, Sendable {
    case opaqueEditor, chromeGlass, translucentGlass
}

@MainActor
package final class ModuleSettingsStore {
    package enum Change: Equatable, Sendable {
        case enabled(ModuleID, Bool)
        case inlayHints
        case goplsPath
        case appearanceMode
        case glassSurfaceMode
        case editorBackdropOpacity
        case themeSelection
    }

    private let defaults: UserDefaults
    package let events: EventBus
    // Keep existing Go preferences when upgrading from Phase 4.
    private static let inlayHintsKey = "LiteEdit.Go.InlayHints"
    package static let goplsPathKey = "LiteEdit.goplsPath"
    private static let appearanceModeKey = "LiteEdit.AppearanceMode"
    private static let surfaceKey = "LiteEdit.GlassSurfaceMode"
    private static let opacityKey = "LiteEdit.EditorBackdropOpacity"
    private static let lightThemeKey = "LiteEdit.LightThemeID"
    private static let darkThemeKey = "LiteEdit.DarkThemeID"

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

    package var glassSurfaceMode: GlassSurfaceMode {
        get { defaults.string(forKey: Self.surfaceKey).flatMap(GlassSurfaceMode.init(rawValue:)) ?? .chromeGlass }
        set {
            guard newValue != glassSurfaceMode else { return }
            defaults.set(newValue.rawValue, forKey: Self.surfaceKey)
            events.emit(.moduleSettingsChanged(.glassSurfaceMode))
        }
    }

    package var editorBackdropOpacity: Double {
        get { Self.clampOpacity(defaults.object(forKey: Self.opacityKey) as? Double ?? 0.92) }
        set {
            let value = Self.clampOpacity(newValue)
            guard value != editorBackdropOpacity else { return }
            defaults.set(value, forKey: Self.opacityKey)
            events.emit(.moduleSettingsChanged(.editorBackdropOpacity))
        }
    }

    package var lightThemeID: String {
        get { defaults.string(forKey: Self.lightThemeKey) ?? "xcode-light" }
        set { setThemeID(newValue, current: lightThemeID, key: Self.lightThemeKey) }
    }

    package var darkThemeID: String {
        get { defaults.string(forKey: Self.darkThemeKey) ?? "xcode-dark" }
        set { setThemeID(newValue, current: darkThemeID, key: Self.darkThemeKey) }
    }

    private static func clampOpacity(_ value: Double) -> Double {
        value.isNaN ? 0.92 : min(1, max(0.60, value))
    }

    private func setThemeID(_ value: String, current: String, key: String) {
        guard value != current else { return }
        defaults.set(value, forKey: key)
        events.emit(.moduleSettingsChanged(.themeSelection))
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
