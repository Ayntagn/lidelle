import AppKit
import LiteEditCore
@testable import LiteEditEditor
import XCTest

final class InlineBlameTests: XCTestCase {
    @MainActor
    func testInlineBlameRespectsSettingsEditsAndViewport() throws {
        _ = NSApplication.shared
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "InlineBlame-\(UUID())"))
        let events = EventBus()
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        let store = DocumentStore(events: events)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("InlineBlame-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try "let value = 5\nnext\n".write(to: url, atomically: true, encoding: .utf8)
        let document = try store.openFile(url: url, inNewTab: true)
        let editor = EditorViewController(documents: store, events: events, settings: settings)
        editor.view.frame = NSRect(x: 0, y: 0, width: 360, height: 180)
        editor.view.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(editor.textView as? EditorTextView)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.layoutManager?.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let label = String(repeating: "Long commit summary ", count: 40)

        editor.setInlineBlame(label, for: document.id, revision: document.revision, line: 1) {}
        XCTAssertNil(view.inlineBlameDrawing())

        settings.inlineBlameEnabled = true
        editor.setInlineBlame(label, for: document.id, revision: document.revision, line: 1) {}
        let drawing = try XCTUnwrap(view.inlineBlameDrawing())
        XCTAssertLessThanOrEqual(drawing.rect.maxX, view.visibleRect.maxX)
        XCTAssertGreaterThan(drawing.rect.minX, view.visibleRect.minX)
        XCTAssertEqual(store.document(id: document.id)?.content, "let value = 5\nnext\n")

        view.setSelectedRange(NSRange(location: 14, length: 0))
        XCTAssertNil(view.inlineBlameDrawing(), "Changing lines must immediately hide the old annotation")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        store.updateContent(id: document.id, content: "changed\nnext\n")
        XCTAssertNil(view.inlineBlameDrawing(), "Editing must invalidate the earlier annotation")
        editor.setInlineBlame(label, for: document.id, revision: document.revision, line: 1) {}
        XCTAssertNil(view.inlineBlameDrawing(), "A result for an earlier revision must be discarded")
        XCTAssertEqual(store.document(id: document.id)?.content, "changed\nnext\n")
    }
}
