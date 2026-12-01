@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
import AppKit
import LiteEditCore
@testable import LiteEditApp
import XCTest

final class CommandPaletteTests: XCTestCase {
    @MainActor
    private final class Availability {
        var isEnabled = true
    }

    @MainActor
    func testMenuKeepsQuickOpenAndBindsShiftCommandPToCommandPalette() async throws {
        _ = NSApplication.shared
        let mainMenu = NSApp.mainMenu
        let windowsMenu = NSApp.windowsMenu
        defer {
            NSApp.mainMenu = mainMenu
            NSApp.windowsMenu = windowsMenu
        }
        let delegate = AppDelegate()
        delegate.buildMenu()
        let find = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == L10n.text("Find") })
        let quickOpen = try XCTUnwrap(find.items.first { ($0.representedObject as? CommandID) == .quickOpen })
        let palette = try XCTUnwrap(find.items.first { ($0.representedObject as? CommandID) == .commandPalette })
        XCTAssertEqual(quickOpen.keyEquivalent, "p")
        XCTAssertEqual(quickOpen.keyEquivalentModifierMask, .command)
        XCTAssertEqual(palette.keyEquivalent.lowercased(), "p")
        XCTAssertEqual(palette.keyEquivalentModifierMask, [.command, .shift])
    }

    @MainActor
    func testPaletteRunsRankedAvailableCommandAndRevalidatesSelectionOnReturn() async throws {
        _ = NSApplication.shared
        let commands = CommandRegistry()
        let alpha = CommandID("alpha")
        let beta = CommandID("beta")
        let availability = Availability()
        var executions: [CommandID] = []
        commands.register(.init(id: alpha, title: "Open Alpha", category: "Test")) { executions.append(alpha) }
        commands.register(.init(id: beta, title: "Open Beta", category: "Test", keywords: ["fixture"],
                                isEnabled: { availability.isEnabled })) { executions.append(beta) }
        commands.recordExecution(beta)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let panel = QuickOpenPanel(relativeTo: window, source: .commands(commands))
        defer { panel.dismiss() }
        window.orderFront(nil)
        panel.present(in: window)
        let search = try XCTUnwrap(descendant(NSTextField.self, in: panel.contentView) {
            $0.placeholderString == L10n.text("Type a command…")
        })
        let scroll = try XCTUnwrap(descendant(NSScrollView.self, in: panel.contentView))
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(table.numberOfRows, 2)
        let editor = NSTextView()
        XCTAssertTrue(panel.control(search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(executions, [beta])
        XCTAssertFalse(panel.isVisible)

        panel.present(in: window)
        search.stringValue = "fixture"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(table.numberOfRows, 1)
        availability.isEnabled = false
        XCTAssertTrue(panel.control(search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(executions, [beta])
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertTrue(panel.isVisible)
    }

    @MainActor
    func testSearchDiscoverabilityUsesPaneAndModuleAvailabilityBeforeActivation() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertTrue(commands.searchCommands(query: "uncommitted").map(\.id).contains(.gitAllChanges))
        XCTAssertTrue(commands.searchCommands(query: "document outline").map(\.id).contains(.showOutline))
        XCTAssertFalse(commands.searchCommands(query: "definition").map(\.id).contains(.goToDefinition))
        XCTAssertEqual(commands.descriptor(for: .goToDefinition)?.shortcutDisplay, "⌃⌘J")
        XCTAssertEqual(commands.descriptor(for: .showSourceControl)?.shortcutDisplay, "⌃⇧G")
        XCTAssertFalse(commands.isEnabled(PaneCommand.mergeAllPanes.descriptor.id))

        XCTAssertTrue(commands.execute(PaneCommand.splitRight.descriptor.id))
        XCTAssertTrue(commands.searchCommands(query: "merge").map(\.id).contains(PaneCommand.mergeAllPanes.descriptor.id))
        coordinator.settings.setEnabled(false, for: .sourceControl)
        coordinator.settings.setEnabled(false, for: .languageSupport)
        XCTAssertFalse(commands.isEnabled(.gitAllChanges))
        XCTAssertFalse(commands.isEnabled(.showOutline))
    }

    @MainActor
    func testViewportAidCommandsToggleAndPersistDefaultSettings() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        defer { coordinator.window?.close() }
        for aid in ViewportAid.allCases {
            let id = CommandID("editor.toggle.\(aid.rawValue)")
            XCTAssertTrue(coordinator.settings.isViewportAidEnabled(aid))
            XCTAssertTrue(commands.searchCommands(query: aid.title).map(\.id).contains(id))
            XCTAssertTrue(commands.execute(id))
            XCTAssertFalse(ModuleSettingsStore(defaults: defaults).isViewportAidEnabled(aid))
            XCTAssertTrue(commands.execute(id))
            XCTAssertTrue(ModuleSettingsStore(defaults: defaults).isViewportAidEnabled(aid))
        }
    }

    @MainActor
    func testEscapeReturnsFocusToTheFocusedSplitEditor() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        window.makeKeyAndOrderFront(nil)
        coordinator.activeEditor.focus()
        let responder = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(responder.isDescendant(of: coordinator.activeEditor.view))
        coordinator.showCommandPalette()
        let palette = try XCTUnwrap(coordinator.commandPalette)
        XCTAssertTrue(palette.parent === window)
        palette.cancelOperation(nil)
        XCTAssertFalse(palette.isVisible)
        XCTAssertTrue(window.firstResponder === responder)
    }

    @MainActor
    private func descendant<T: NSView>(_ type: T.Type, in view: NSView?,
                                       where matches: (T) -> Bool = { _ in true }) -> T? {
        if let view = view as? T, matches(view) { return view }
        return view?.subviews.compactMap { self.descendant(type, in: $0, where: matches) }.first
    }
}
