@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginProjectSearch
import AppKit
import LiteEditCore
@testable import LiteEditApp
@testable import LiteEditEditor
import XCTest

final class ProjectReplaceTests: XCTestCase {
    @MainActor
    func testProjectReplacePreviewAppliesIncludedFilesAndGroupsSharedBufferUndo() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let openURL = root.appendingPathComponent("a-open.txt")
        let closedURL = root.appendingPathComponent("b-closed.txt")
        let excludedURL = root.appendingPathComponent("c-excluded.txt")
        try "cat\n".write(to: openURL, atomically: true, encoding: .utf8)
        for url in [closedURL, excludedURL] {
            try "cat\n".write(to: url, atomically: true, encoding: .utf8)
        }
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let document = try documents.openFile(url: openURL, inNewTab: true)
        documents.updateContent(id: document.id, content: "🪶 cat cat\n")
        let leftID = documents.paneTree.focusedPaneID
        documents.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let left = EditorViewController(documents: documents, events: events, paneID: leftID, presentations: presentations)
        let right = EditorViewController(documents: documents, events: events, paneID: documents.paneTree.focusedPaneID,
                                         presentations: presentations)
        _ = left.view
        _ = right.view

        let controller = ProjectSearchViewController(
            documents: documents,
            applyBuffers: { left.applyTextEditGroups($0, actionName: L10n.text("Replace All")) },
            openMatch: { _, _, _ in }
        )
        controller.setRoot(root)
        let view = controller.view
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 490)
        let buttons = descendants(of: view, type: NSButton.self)
        let toggle = try XCTUnwrap(buttons.first { $0.toolTip == L10n.text("Toggle Replace") })
        toggle.performClick(nil)
        let query = try XCTUnwrap(descendants(of: view, type: NSSearchField.self).first)
        query.stringValue = "cat"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        let replacement = try XCTUnwrap(descendants(of: view, type: NSTextField.self)
            .first { $0.placeholderString == L10n.text("Replace") })
        replacement.stringValue = "dog"
        let preview = try XCTUnwrap(buttons.first { $0.title == L10n.text("Preview Replace") })
        let apply = try XCTUnwrap(buttons.first { $0.title == L10n.text("Replace All") })
        view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(apply.convert(apply.bounds, to: view).maxX, view.bounds.maxX)
        XCTAssertFalse(apply.isEnabled)
        preview.performClick(nil)
        for _ in 0..<100 where !apply.isEnabled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(apply.isEnabled)
        XCTAssertEqual(left.displayedText, "🪶 cat cat\n")
        XCTAssertEqual(try String(contentsOf: closedURL, encoding: .utf8), "cat\n")

        let outline = try XCTUnwrap(descendants(of: view, type: NSOutlineView.self).first)
        XCTAssertEqual(outline.numberOfRows, 6)
        let line = try XCTUnwrap(outline.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertTrue(line.textField?.stringValue.contains("🪶 cat cat") == true)
        XCTAssertTrue(line.textField?.stringValue.contains("🪶 dog dog") == true)
        let excluded = try XCTUnwrap(outline.view(atColumn: 0, row: 4, makeIfNecessary: true))
        let checkbox = try XCTUnwrap(descendants(of: excluded, type: NSButton.self).first { !$0.isHidden })
        checkbox.performClick(nil)
        apply.performClick(nil)

        XCTAssertEqual(left.displayedText, "🪶 dog dog\n")
        XCTAssertEqual(right.displayedText, "🪶 dog dog\n")
        XCTAssertEqual(try String(contentsOf: openURL, encoding: .utf8), "cat\n")
        XCTAssertEqual(try String(contentsOf: closedURL, encoding: .utf8), "dog\n")
        XCTAssertEqual(try String(contentsOf: excludedURL, encoding: .utf8), "cat\n")
        right.textView.undoManager?.undo()
        XCTAssertEqual(left.displayedText, "🪶 cat cat\n")
        XCTAssertEqual(documents.document(id: document.id)?.revision, 3)
    }

    @MainActor
    private func descendants<View: NSView>(of view: NSView, type: View.Type) -> [View] {
        view.subviews.flatMap { child in
            (child as? View).map { [$0] } ?? descendants(of: child, type: type)
        }
    }
}
