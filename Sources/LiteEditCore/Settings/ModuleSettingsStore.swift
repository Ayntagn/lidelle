import Foundation

package enum ModuleID: String, CaseIterable, Sendable {
    case sourceControl
    case search
    case languageSupport
    case markdownPreview
    case explorer
    case mediaPreview
    case shell
    case reviewWindow
}

package enum AppLanguageMode: String, Codable, CaseIterable, Sendable {
    case system, english, simplifiedChinese
}

package enum AppAppearanceMode: String, CaseIterable, Sendable {
    case system, light, dark
}

package enum GlassSurfaceMode: String, CaseIterable, Sendable {
    case opaqueEditor, chromeGlass, translucentGlass
}

package enum LSPStartupMode: String, CaseIterable, Sendable {
    case onDemand, automatic, disabled

    package var title: String {
        switch self {
        case .onDemand: return "On Demand (Recommended)"
        case .automatic: return "Automatic"
        case .disabled: return "Disabled"
        }
    }
}

package enum ViewportAid: String, CaseIterable, Sendable {
    case stickyScroll, gitGutterBars, bracketColorization, overviewBar, codeFolding, indentGuides

    package var title: String {
        switch self {
        case .stickyScroll: return "Sticky Scroll"
        case .gitGutterBars: return "Git Gutter Bars"
        case .bracketColorization: return "Bracket Colorization"
        case .overviewBar: return "Overview Bar"
        case .codeFolding: return "Code Folding"
        case .indentGuides: return "Indent Guides"
        }
    }
}

package enum InvisibleCharactersMode: String, CaseIterable, Sendable {
    case off, selection, trailing, all

    package var title: String {
        switch self {
        case .off: return "Off"
        case .selection: return "Selection"
        case .trailing: return "Trailing Whitespace"
        case .all: return "All"
        }
    }

    package var commandTitle: String {
        switch self {
        case .off: return "Hide Invisible Characters"
        case .selection: return "Show Invisible Characters in Selection"
        case .trailing: return "Show Trailing Whitespace"
        case .all: return "Show All Invisible Characters"
        }
    }
}

package struct LanguageServerConfiguration: Codable, Hashable, Sendable {
    package var enabled: Bool
    package var executablePath: String?
    package var arguments: [String]?
    package var presetID: String?

    package init(enabled: Bool = true, executablePath: String? = nil, arguments: [String]? = nil,
                 presetID: String? = nil) {
        self.enabled = enabled
        self.executablePath = executablePath
        self.arguments = arguments
        self.presetID = presetID
    }
}

@MainActor
package final class ModuleSettingsStore {
    package enum Change: Equatable, Sendable {
        case enabled(ModuleID, Bool)
        case pluginEnabled(String, Bool)
        case inlayHints
        case goplsPath
        case languageServers
        case lspStartupMode
        case languageMode
        case appearanceMode
        case glassSurfaceMode
        case editorBackdropOpacity
        case editorFontSize
        case themeSelection
        case viewportAid(ViewportAid)
        case invisibleCharacters
        case inlineBlame
        case inlinePrediction
    }

    private let defaults: UserDefaults
    package let events: EventBus
    // Keep existing Go preferences when upgrading from Phase 4.
    private static let inlayHintsKey = "LiteEdit.Go.InlayHints"
    package static let goplsPathKey = "LiteEdit.goplsPath"
    private static let lspStartupModeKey = "LiteEdit.LSPStartupMode"
    private static let appearanceModeKey = "LiteEdit.AppearanceMode"
    private static let surfaceKey = "LiteEdit.GlassSurfaceMode"
    private static let opacityKey = "LiteEdit.EditorBackdropOpacity"
    private static let editorFontSizeKey = "Lidelle.EditorFontSize"
    package static let defaultEditorFontSize = 13.0
    private static let lightThemeKey = "LiteEdit.LightThemeID"
    private static let darkThemeKey = "LiteEdit.DarkThemeID"

    package init(defaults: UserDefaults = .standard, events: EventBus? = nil) {
        self.defaults = defaults
        self.events = events ?? EventBus()
    }

    package func isEnabled(_ module: ModuleID) -> Bool {
        isEnabled(module, defaultValue: true)
    }

    package func isEnabled(_ module: ModuleID, defaultValue: Bool) -> Bool {
        defaults.object(forKey: key(for: module)) as? Bool ?? defaultValue
    }

    package func isPluginEnabled(_ id: String, defaultValue: Bool = true) -> Bool {
        if let module = ModuleID(rawValue: id) { return isEnabled(module, defaultValue: defaultValue) }
        return defaults.object(forKey: "LiteEdit.Plugin.External.\(id)") as? Bool ?? defaultValue
    }

    package func setPluginEnabled(_ enabled: Bool, for id: String, defaultValue: Bool = true) {
        if let module = ModuleID(rawValue: id) {
            setEnabled(enabled, for: module, defaultValue: defaultValue)
        } else if enabled != isPluginEnabled(id, defaultValue: defaultValue) {
            defaults.set(enabled, forKey: "LiteEdit.Plugin.External.\(id)")
            events.emit(.moduleSettingsChanged(.pluginEnabled(id, enabled)))
        }
    }

    package var languageMode: AppLanguageMode {
        get { defaults.string(forKey: "LiteEdit.LanguageMode").flatMap(AppLanguageMode.init(rawValue:)) ?? .system }
        set {
            guard newValue != languageMode else { return }
            defaults.set(newValue.rawValue, forKey: "LiteEdit.LanguageMode")
            events.emit(.moduleSettingsChanged(.languageMode))
        }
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

    package var editorFontSize: Double {
        get { Self.clampFontSize(defaults.object(forKey: Self.editorFontSizeKey) as? Double ?? Self.defaultEditorFontSize) }
        set {
            let size = Self.clampFontSize(newValue)
            guard size != editorFontSize else { return }
            defaults.set(size, forKey: Self.editorFontSizeKey)
            events.emit(.moduleSettingsChanged(.editorFontSize))
        }
    }

    package func zoomIn() { editorFontSize += 1 }
    package func zoomOut() { editorFontSize -= 1 }
    package func resetZoom() { editorFontSize = Self.defaultEditorFontSize }

    private static func clampFontSize(_ value: Double) -> Double {
        value.isNaN ? defaultEditorFontSize : min(32, max(9, value))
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
        setEnabled(enabled, for: module, defaultValue: true)
    }

    package func setEnabled(_ enabled: Bool, for module: ModuleID, defaultValue: Bool) {
        guard enabled != isEnabled(module, defaultValue: defaultValue) else { return }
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

    package var languageServerConfigurations: [DocumentLanguage: LanguageServerConfiguration] {
        get {
            guard let data = defaults.data(forKey: "LiteEdit.LanguageServers"),
                  let stored = try? JSONDecoder().decode([String: LanguageServerConfiguration].self, from: data)
            else { return [:] }
            return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
                DocumentLanguage(rawValue: key).map { ($0, value) }
            })
        }
        set {
            guard newValue != languageServerConfigurations else { return }
            let stored = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })
            guard let data = try? JSONEncoder().encode(stored) else { return }
            defaults.set(data, forKey: "LiteEdit.LanguageServers")
            events.emit(.moduleSettingsChanged(.languageServers))
        }
    }

    package var lspStartupMode: LSPStartupMode {
        get { defaults.string(forKey: Self.lspStartupModeKey).flatMap(LSPStartupMode.init(rawValue:)) ?? .onDemand }
        set {
            guard newValue != lspStartupMode else { return }
            defaults.set(newValue.rawValue, forKey: Self.lspStartupModeKey)
            events.emit(.moduleSettingsChanged(.lspStartupMode))
        }
    }

    package var stickyScrollEnabled: Bool {
        get { isViewportAidEnabled(.stickyScroll) }
        set { setViewportAid(.stickyScroll, enabled: newValue) }
    }

    package var gitGutterBarsEnabled: Bool {
        get { isViewportAidEnabled(.gitGutterBars) }
        set { setViewportAid(.gitGutterBars, enabled: newValue) }
    }

    package var bracketColorizationEnabled: Bool {
        get { isViewportAidEnabled(.bracketColorization) }
        set { setViewportAid(.bracketColorization, enabled: newValue) }
    }

    package var overviewBarEnabled: Bool {
        get { isViewportAidEnabled(.overviewBar) }
        set { setViewportAid(.overviewBar, enabled: newValue) }
    }

    package var invisibleCharactersMode: InvisibleCharactersMode {
        get { defaults.string(forKey: "LiteEdit.Editor.InvisibleCharacters").flatMap(InvisibleCharactersMode.init(rawValue:)) ?? .off }
        set {
            guard newValue != invisibleCharactersMode else { return }
            defaults.set(newValue.rawValue, forKey: "LiteEdit.Editor.InvisibleCharacters")
            events.emit(.moduleSettingsChanged(.invisibleCharacters))
        }
    }

    package var inlineBlameEnabled: Bool {
        get { defaults.bool(forKey: "LiteEdit.Editor.InlineBlame") }
        set {
            guard newValue != inlineBlameEnabled else { return }
            defaults.set(newValue, forKey: "LiteEdit.Editor.InlineBlame")
            events.emit(.moduleSettingsChanged(.inlineBlame))
        }
    }

    package var inlinePredictionEnabled: Bool {
        get { defaults.object(forKey: "LiteEdit.InlinePredictionEnabled") as? Bool ?? true }
        set {
            guard newValue != inlinePredictionEnabled else { return }
            defaults.set(newValue, forKey: "LiteEdit.InlinePredictionEnabled")
            events.emit(.moduleSettingsChanged(.inlinePrediction))
        }
    }

    package func isViewportAidEnabled(_ aid: ViewportAid) -> Bool {
        defaults.object(forKey: "LiteEdit.Editor.\(aid.rawValue).Enabled") as? Bool ?? true
    }

    package func setViewportAid(_ aid: ViewportAid, enabled: Bool) {
        guard enabled != isViewportAidEnabled(aid) else { return }
        defaults.set(enabled, forKey: "LiteEdit.Editor.\(aid.rawValue).Enabled")
        events.emit(.moduleSettingsChanged(.viewportAid(aid)))
    }

    package var formatterOverrides: [ExternalFormatterService.Tool: String] {
        get {
            let paths = defaults.dictionary(forKey: "LiteEdit.FormatterPaths") as? [String: String] ?? [:]
            return Dictionary(uniqueKeysWithValues: ExternalFormatterService.Tool.allCases.compactMap { tool in
                paths[tool.rawValue].map { (tool, $0) }
            })
        }
        set {
            defaults.set(Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) }),
                         forKey: "LiteEdit.FormatterPaths")
        }
    }

    private func key(for module: ModuleID) -> String {
        "LiteEdit.Module.\(module.rawValue).Enabled"
    }
}
