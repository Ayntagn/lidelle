@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
import AppKit
import LiteEditCore
@testable import LiteEditApp
import XCTest

final class RecentNavigationTests: XCTestCase {
    @MainActor
    func testWelcomeActionsAndRecentProjectPickerUsePersistedFolders() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteEditProject-\(suite)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        RecentItems.addFolder(folder, in: defaults)
        let commands = CommandRegistry(present: L10n.command)
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults, startsWithWelcome: true)
        let window = try XCTUnwrap(coordinator.window)
        coordinator.showWindow(nil)
        defer { window.close() }

        XCTAssertTrue(coordinator.workspaceVC.showsWelcome)
        XCTAssertFalse(coordinator.hasSelectedTab)
        let shortcut = try keyEvent(35, characters: "p", flags: [.command, .control], in: window)
        XCTAssertTrue(coordinator.handleRecentNavigation(shortcut, in: window))
        let picker = try XCTUnwrap(coordinator.recentProjectsPicker)
        XCTAssertEqual(picker.resultTitles, [folder.lastPathComponent])
        let search = try XCTUnwrap(descendants(of: try XCTUnwrap(picker.contentView))
            .compactMap { $0 as? NSTextField }.first { $0.isEditable })
        search.stringValue = "LitePrj"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(picker.resultTitles, [folder.lastPathComponent])
        search.stringValue = "no-such-project-999"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertTrue(picker.resultTitles.isEmpty)
        search.stringValue = "LitePrj"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        picker.confirmSelection(at: 0)
        XCTAssertEqual(coordinator.workspace.rootURL?.standardizedFileURL.path, folder.standardizedFileURL.path)
        XCTAssertFalse(coordinator.workspaceVC.showsWelcome)

        XCTAssertTrue(commands.execute(.showWelcome))
        XCTAssertTrue(coordinator.workspaceVC.showsWelcome)
        let newButton = try XCTUnwrap(descendants(of: coordinator.workspaceVC.view)
            .compactMap { $0 as? NSButton }.first { $0.title == L10n.text("New File") })
        newButton.performClick(nil)
        XCTAssertTrue(coordinator.hasSelectedTab)
        XCTAssertFalse(coordinator.workspaceVC.showsWelcome)
    }

    @MainActor
    func testMRUOverlayCyclesAcrossPanesCommitsOnReleaseAndCancelsOnEscape() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close() }
        let original = coordinator.editorLayout.focusedPaneID
        XCTAssertTrue(coordinator.splitPane(.sideBySide),
                      "\(window.frame) / \(coordinator.workspaceVC.focusedPane.view.bounds)")
        let right = coordinator.editorLayout.focusedPaneID
        coordinator.newDocument()
        let current = coordinator.editorLayout.focusedDocumentID
        let next = try keyEvent(48, characters: "\t", flags: [.control], in: window)
        let previous = try keyEvent(48, characters: "\t", flags: [.control, .shift], in: window)
        let escape = try keyEvent(53, characters: "\u{1b}", flags: [.control], in: window)
        let enter = try keyEvent(36, characters: "\r", flags: [.control], in: window)
        let release = try keyEvent(59, characters: "", flags: [], type: .flagsChanged, in: window)

        XCTAssertTrue(coordinator.handleRecentNavigation(next, in: window))
        XCTAssertTrue(coordinator.handleRecentNavigation(next, in: window))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, current)
        XCTAssertTrue(coordinator.handleRecentNavigation(escape, in: window))
        XCTAssertFalse(coordinator.handleRecentNavigation(release, in: window))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, right)
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, current)

        XCTAssertTrue(coordinator.handleRecentNavigation(previous, in: window))
        XCTAssertTrue(coordinator.handleRecentNavigation(release, in: window))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, original)
        XCTAssertTrue(coordinator.handleRecentNavigation(next, in: window))
        XCTAssertTrue(coordinator.handleRecentNavigation(enter, in: window))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, right)
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, current)

        XCTAssertTrue(commands.execute(.previousRecentTab))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, original)
        XCTAssertTrue(commands.execute(.previousRecentTab))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, right)
    }

    @MainActor
    private func keyEvent(_ code: UInt16, characters: String, flags: NSEvent.ModifierFlags,
                          type: NSEvent.EventType = .keyDown, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
