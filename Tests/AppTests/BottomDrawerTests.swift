import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

final class BottomDrawerTests: XCTestCase {
    @MainActor
    func testEscapeCollapsesOnlyWhenDrawerHasFocusAndRestoresEditorFocus() throws {
        try withDrawer { coordinator, window, drawer in
            let editor = coordinator.activeEditor.textView
            XCTAssertTrue(window.makeFirstResponder(editor))
            try sendKey(53, characters: "\u{1b}", to: window)
            XCTAssertTrue(coordinator.isDrawerVisible)

            let filter = try XCTUnwrap(descendants(of: drawer.view).compactMap { $0 as? NSSearchField }.first)
            XCTAssertTrue(window.makeFirstResponder(filter))
            XCTAssertTrue((window.firstResponder as? NSTextView)?.isFieldEditor == true)
            try sendKey(53, characters: "\u{1b}", to: window)
            XCTAssertFalse(coordinator.isDrawerVisible)
            XCTAssertTrue(window.firstResponder === editor)
        }
    }

    @MainActor
    func testDrawerTableUsesLeftAndRightToSwitchSections() throws {
        try withDrawer { _, window, drawer in
            drawer.log("Build finished")
            let table = try XCTUnwrap(descendants(of: drawer.view).compactMap { $0 as? NSTableView }.first)
            XCTAssertTrue(window.makeFirstResponder(table))
            XCTAssertEqual(table.numberOfRows, 0)

            try sendKey(124, characters: String(UnicodeScalar(NSRightArrowFunctionKey)!), to: window)
            XCTAssertEqual(table.accessibilityLabel(), L10n.text("Output"))
            XCTAssertEqual(table.numberOfRows, 1)
            XCTAssertTrue(window.firstResponder === table)

            try sendKey(123, characters: String(UnicodeScalar(NSLeftArrowFunctionKey)!), to: window)
            XCTAssertTrue(table.accessibilityLabel()?.hasPrefix(L10n.text("Diagnostics")) == true)
            XCTAssertEqual(table.numberOfRows, 0)
        }
    }

    @MainActor
    func testOutputContextMenuClearsLogWithOnlySectionButtonsVisible() throws {
        try withDrawer { _, window, drawer in
            drawer.log("Build finished")
            drawer.log("Workspace opened")
            let chrome = descendants(of: drawer.view).compactMap { $0 as? ChromeIconButton }
            XCTAssertTrue(chrome.isEmpty)
            let switcher = try XCTUnwrap(descendants(of: drawer.view).compactMap { $0 as? IconSwitcher }.first)
            XCTAssertTrue(switcher.subviews.isEmpty)
            let choices = try XCTUnwrap(switcher.accessibilityChildren() as? [ChromeAccessibilityElement])
            XCTAssertEqual(choices.compactMap { $0.accessibilityLabel() }, [L10n.text("Diagnostics"), L10n.text("Output")])
            XCTAssertTrue(try XCTUnwrap(choices.last).accessibilityPerformPress())

            let table = try XCTUnwrap(descendants(of: drawer.view).compactMap { $0 as? NSTableView }.first)
            XCTAssertEqual(table.numberOfRows, 2)
            let cursor = table.convert(NSPoint(x: table.rect(ofRow: 0).midX, y: table.rect(ofRow: 0).midY), to: nil)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: cursor,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            let clear = try XCTUnwrap(table.menu(for: click)?.items.first { $0.title == L10n.text("Clear Activity Log") })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(clear.action), to: clear.target, from: clear))
            XCTAssertTrue(drawer.activityMessages.isEmpty)
            XCTAssertEqual(table.numberOfRows, 0)
        }
    }

    @MainActor
    private func withDrawer(_ test: (WindowCoordinator, NSWindow, BottomDrawerViewController) throws -> Void) throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 700))
        window.makeKeyAndOrderFront(nil)
        coordinator.setDrawerVisible(true)
        window.contentView?.layoutSubtreeIfNeeded()
        try test(coordinator, window, XCTUnwrap(coordinator.drawerVC))
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @MainActor
    private func sendKey(_ keyCode: UInt16, characters: String, to window: NSWindow) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
    }
}
