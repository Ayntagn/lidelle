import Foundation
import LiteEditCore
import XCTest

final class ModuleSettingsStoreTests: XCTestCase {
    @MainActor
    func testEditorZoomClampsAndPersistsOnlyChanges() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ModuleSettingsStore(defaults: defaults)
        var changes: [EditorEvent] = []
        settings.events.subscribe { changes.append($0) }

        XCTAssertEqual(settings.editorFontSize, 13)
        settings.zoomIn()
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).editorFontSize, 14)
        settings.editorFontSize = 100
        settings.zoomIn()
        XCTAssertEqual(defaults.double(forKey: "Lidelle.EditorFontSize"), 32)
        settings.editorFontSize = -100
        settings.zoomOut()
        XCTAssertEqual(settings.editorFontSize, 9)
        settings.resetZoom()
        settings.editorFontSize = .nan
        XCTAssertEqual(settings.editorFontSize, 13)
        XCTAssertEqual(changes, Array(repeating: .moduleSettingsChanged(.editorFontSize), count: 4))
    }

    @MainActor
    func testLanguageServerStartupDefaultsToOnDemandAndPersistsChanges() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let events = EventBus()
        var changes: [EditorEvent] = []
        events.subscribe { changes.append($0) }
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        XCTAssertEqual(settings.lspStartupMode, .onDemand)

        settings.lspStartupMode = .automatic
        settings.lspStartupMode = .automatic
        XCTAssertEqual(defaults.string(forKey: "LiteEdit.LSPStartupMode"), "automatic")
        settings.lspStartupMode = .disabled
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).lspStartupMode, .disabled)
        XCTAssertEqual(changes, [.moduleSettingsChanged(.lspStartupMode), .moduleSettingsChanged(.lspStartupMode)])

        defaults.set("unrecognized", forKey: "LiteEdit.LSPStartupMode")
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).lspStartupMode, .onDemand)
    }

    @MainActor
    func testLanguageServerSettingsPreservePerLanguageArgumentsAndEnabledState() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let events = EventBus()
        var changes: [EditorEvent] = []
        events.subscribe { changes.append($0) }
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        settings.goplsPath = "~/old/gopls"
        let configurations: [DocumentLanguage: LanguageServerConfiguration] = [
            .python: .init(executablePath: "/Applications/My Tools/ruff", arguments: ["server", "with spaces", ""],
                           presetID: "ruff"),
            .javascript: .init(enabled: false),
            .typescript: .init(arguments: []),
        ]
        settings.languageServerConfigurations = configurations
        settings.languageServerConfigurations = configurations

        let reopened = ModuleSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.languageServerConfigurations, configurations)
        XCTAssertEqual(reopened.goplsPath, "~/old/gopls")
        XCTAssertEqual(changes, [.moduleSettingsChanged(.goplsPath), .moduleSettingsChanged(.languageServers)])
    }

    @MainActor
    func testAppearanceDefaultsToSystemAndPersistsChanges() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let events = EventBus()
        var changes: [EditorEvent] = []
        events.subscribe { changes.append($0) }
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        XCTAssertEqual(settings.appearanceMode, .system)

        settings.appearanceMode = .dark
        settings.appearanceMode = .dark
        let reopened = ModuleSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.appearanceMode, .dark)
        settings.appearanceMode = .light
        XCTAssertEqual(reopened.appearanceMode, .light)
        settings.appearanceMode = .system
        XCTAssertEqual(reopened.appearanceMode, .system)
        XCTAssertEqual(changes, [.moduleSettingsChanged(.appearanceMode),
                                 .moduleSettingsChanged(.appearanceMode),
                                 .moduleSettingsChanged(.appearanceMode)])
    }

    @MainActor
    func testSettingsPersistAndKeepLegacyGoPreferences() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "LiteEdit.Go.InlayHints")
        let settings = ModuleSettingsStore(defaults: defaults)
        XCTAssertTrue(ModuleID.allCases.allSatisfy(settings.isEnabled))
        XCTAssertFalse(settings.inlayHintsEnabled)
        settings.setEnabled(false, for: .search)
        settings.inlayHintsEnabled = true
        settings.goplsPath = "  ~/bin/gopls  "

        let reopened = ModuleSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertFalse(reopened.isEnabled(.search))
        XCTAssertTrue(reopened.isEnabled(.sourceControl))
        XCTAssertTrue(reopened.inlayHintsEnabled)
        XCTAssertEqual(reopened.goplsPath, "~/bin/gopls")
        reopened.goplsPath = "  "
        XCTAssertNil(settings.goplsPath)
    }

    @MainActor
    func testDisablingTearsDownActiveModuleAndGatesFactory() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ModuleSettingsStore(defaults: defaults)
        let events = EventBus()
        let panels = PanelRegistry()
        let context = ModuleContext(workspace: WorkspaceService(events: events),
                                    documents: DocumentStore(events: events),
                                    commands: CommandRegistry(), panels: panels, events: events)
        let registry = ModuleRegistry(context: context, settings: settings)
        let id = ModuleID.markdownPreview.rawValue
        let panel = PanelID(id)
        var activations = 0
        registry.register(id: id) {
            activations += 1
            return SettingsTestModule(id: id, panel: panel)
        }

        try await registry.activate(id: id)
        XCTAssertTrue(registry.isActive(id: id))
        XCTAssertEqual(panels.descriptors.map(\.id), [panel])
        settings.setEnabled(false, for: .markdownPreview)
        XCTAssertFalse(registry.isActive(id: id))
        XCTAssertTrue(panels.descriptors.isEmpty)
        do {
            try await registry.activate(id: id)
            XCTFail("A disabled module should reject activation")
        } catch {
            XCTAssertEqual(error as? ModuleRegistry.ActivationError, .disabled(id))
        }
        XCTAssertEqual(activations, 1)
        settings.setEnabled(true, for: .markdownPreview)
        try await registry.activate(id: id)
        XCTAssertEqual(activations, 2)
        XCTAssertTrue(registry.isActive(id: id))
    }
}

@MainActor
private final class SettingsTestModule: EditorModule {
    let id: String
    private let panel: PanelID
    private var panels: PanelRegistry?

    init(id: String, panel: PanelID) {
        self.id = id
        self.panel = panel
    }

    func activate(context: ModuleContext) async throws {
        panels = context.panels
        context.panels.register(PanelDescriptor(id: panel, placement: .sidebar, title: id) { NSObject() })
    }

    func deactivate() {
        panels?.unregister(panel)
    }
}
