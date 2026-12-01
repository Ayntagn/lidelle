@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginExplorer
import AppKit
import LiteEditCore
import LiteEditEditor
@testable import LiteEditApp
import XCTest

final class PolishPassTests: XCTestCase {
    @MainActor
    func testExplorerFilterRetainsAncestorsAndRestoresTheTree() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("Sources/Utils")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for url in [nested.appendingPathComponent("Helper.swift"), nested.appendingPathComponent("Other.go"),
                    root.appendingPathComponent("Readme.md")] {
            try "".write(to: url, atomically: true, encoding: .utf8)
        }
        let workspace = WorkspaceService(events: EventBus())
        workspace.openFolder(root)
        let explorer = SidebarViewController(workspace: workspace)
        _ = explorer.view
        explorer.openFolder(root)
        await explorer.setFilter("utils/helper")?.value
        let outline = explorer.outlineView!
        func rows() -> [String] {
            (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileItem)?.name }
        }
        XCTAssertEqual(rows(), ["Sources", "Utils", "Helper.swift"])
        explorer.setFilter("")
        XCTAssertEqual(rows(), ["Sources", "Readme.md"])
    }

    @MainActor
    func testHistoryCommandsRestoreVisitedDocumentsAndCarets() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let window = WindowCoordinator(commands: commands, defaults: defaults)
        defer { window.window?.close() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        for url in [first, second] {
            try "line one\nline two".write(to: url, atomically: true, encoding: .utf8)
        }
        XCTAssertFalse(window.navigationHistory.canGoBack)
        window.openFile(first)
        XCTAssertTrue(window.activeEditor.selectUTF16Range(NSRange(location: 9, length: 0)))
        window.openFile(second)
        XCTAssertTrue(window.activeEditor.selectUTF16Range(NSRange(location: 3, length: 0)))
        let split = try XCTUnwrap(window.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        XCTAssertTrue(window.navigationHistory.canGoBack)
        XCTAssertFalse(window.navigationHistory.canGoForward)
        XCTAssertTrue(commands.execute(CommandID("navigation.back")))
        XCTAssertEqual(workspace.breadcrumbs.segmentTitles.last, "first.txt")
        XCTAssertEqual(window.activeEditor.selectedUTF16Range.location, 9)
        XCTAssertTrue(window.navigationHistory.canGoForward)
        XCTAssertTrue(commands.execute(CommandID("navigation.forward")))
        XCTAssertEqual(workspace.breadcrumbs.segmentTitles.last, "second.txt")
        XCTAssertEqual(window.activeEditor.selectedUTF16Range.location, 3)
        XCTAssertFalse(window.navigationHistory.canGoForward)
        await window.prepareForTermination()
    }

    @MainActor
    func testEditorCommandsSelectTabsAndToggleSplitsWithoutLosingDocuments() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close() }
        coordinator.newDocument()
        coordinator.newDocument()
        let tabs = coordinator.editorLayout.focusedPane.tabs.map(\.documentID)
        XCTAssertEqual(tabs.count, 3)
        XCTAssertTrue(commands.execute(CommandID("navigation.selectTab.2")))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, tabs[1])
        XCTAssertTrue(commands.execute(CommandID("navigation.nextTab")))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, tabs[2])
        XCTAssertTrue(commands.execute(CommandID("navigation.nextTab")))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, tabs[0])
        XCTAssertTrue(commands.execute(CommandID("navigation.previousTab")))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, tabs[2])
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(commands.execute(CommandID("navigation.selectTab.1")))
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, tabs[2])
        editor.unmarkText()

        XCTAssertTrue(commands.execute(CommandID("toggleEditorSplit")))
        XCTAssertEqual(coordinator.editorLayout.allPanes.count, 2)
        coordinator.newDocument()
        let newDocumentID = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        XCTAssertTrue(commands.execute(CommandID("toggleEditorSplit")))
        XCTAssertEqual(coordinator.editorLayout.allPanes.count, 1)
        XCTAssertEqual(Set(coordinator.editorLayout.focusedPane.tabs.map(\.documentID)), Set(tabs + [newDocumentID]))
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testInspectorControlsUpdateActiveDocumentAndEditor() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { window.window?.close() }
        window.toggleInspector()
        let inspector = try XCTUnwrap(window.inspectorVC)
        inspector.wrapSwitch.performClick(nil)
        inspector.indentPopup.selectItem(at: 1)
        _ = NSApp.sendAction(try XCTUnwrap(inspector.indentPopup.action), to: inspector.indentPopup.target, from: inspector.indentPopup)
        inspector.tabWidthStepper.integerValue = 8
        _ = NSApp.sendAction(try XCTUnwrap(inspector.tabWidthStepper.action), to: inspector.tabWidthStepper.target, from: inspector.tabWidthStepper)
        inspector.languagePopup.selectItem(at: try XCTUnwrap(DocumentLanguage.allCases.firstIndex(of: .go)))
        _ = NSApp.sendAction(try XCTUnwrap(inspector.languagePopup.action), to: inspector.languagePopup.target, from: inspector.languagePopup)
        XCTAssertEqual(window.activeEditor.textSettings, EditorTextSettings(wrapsLines: false, usesTabs: true, tabWidth: 8))
        XCTAssertEqual(window.activeEditor.selectedLanguage, .go)
        window.newDocument()
        XCTAssertEqual(window.activeEditor.textSettings, EditorTextSettings())
        XCTAssertEqual(window.activeEditor.selectedLanguage, .plainText)
        await window.prepareForTermination()
    }
}
