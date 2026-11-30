import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditEditor

final class SharedDocumentPaneTests: TemporaryDirectoryTestCase {
    @MainActor
    func testOverlappingPanesKeepPaintOnUntouchedLinesAfterAnEdit() throws {
        let fixture = try makePanes(text: "package test\nvar first = 1\nvar last = 2\n")
        let presentation = try XCTUnwrap(fixture.left.documentPresentation)
        let recorder = PaintRecorder()
        presentation.setDecorationProvider(recorder, for: .diagnostics)
        let storage = presentation.storage
        let original = storage.string as NSString
        let fullRange = NSRange(location: 0, length: original.length)
        presentation.highlight(fullRange)
        recorder.ranges = []

        let first = original.range(of: "first")
        fixture.left.textView.insertText("👩‍💻", replacementRange: first)
        let updated = storage.string as NSString
        let changed = updated.lineRange(for: updated.range(of: "👩‍💻"))
        let untouched = updated.range(of: "last")
        try XCTUnwrap(fixture.right.documentPresentation).highlight(untouched)
        presentation.highlight(changed)
        XCTAssertEqual(recorder.ranges, [changed])
    }

    @MainActor
    private final class PaintRecorder: EditorDecorationProvider {
        var ranges: [NSRange] = []

        func render(in storage: NSTextStorage, range: NSRange) {
            ranges.append(range)
        }
    }

    @MainActor
    func testTwoPanesShareOneStorageAndCommitInBothDirections() async throws {
        let fixture = try makePanes(text: "package test\nvar name = \"🙂\"\n")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let storage = try XCTUnwrap(left.textView.textStorage)
        XCTAssertTrue(right.textView.textStorage === storage)
        XCTAssertFalse(left.textView.layoutManager === right.textView.layoutManager)
        XCTAssertFalse(left.textView.textContainer === right.textView.textContainer)
        XCTAssertTrue(left.documentPresentation?.syntax === right.documentPresentation?.syntax)

        var revisions: [Int] = []
        fixture.events.subscribe {
            if case let .documentContentChanged(editedID, revision) = $0, editedID == id { revisions.append(revision) }
        }

        let name = (storage.string as NSString).range(of: "name")
        left.textView.insertText("greeting", replacementRange: name)
        XCTAssertEqual(right.textView.string, "package test\nvar greeting = \"🙂\"\n")
        let emoji = (storage.string as NSString).range(of: "🙂")
        right.textView.insertText("中文", replacementRange: emoji)
        XCTAssertEqual(left.textView.string, "package test\nvar greeting = \"中文\"\n")
        XCTAssertEqual(documents.document(id: id)?.content, left.textView.string)
        XCTAssertEqual(revisions, [1, 2])
    }

    @MainActor
    func testPassiveCaretRebasesAfterMultiRangeUnicodeEdits() async throws {
        let fixture = try makePanes(text: "A🙂\r\nW👩‍💻Z")
        let (left, right, id) = (fixture.left, fixture.right, fixture.id)
        let rightSelection = NSRange(location: 5, length: 1)
        XCTAssertTrue(right.selectUTF16Range(rightSelection))
        let edits = [
            EditorTextEdit(range: NSRange(location: 1, length: 2), newText: "中文🙂"),
            EditorTextEdit(range: NSRange(location: 6, length: 5), newText: "🎉"),
        ]
        XCTAssertTrue(left.applyTextEdits(edits, to: id, revision: 0, actionName: "Replace"))
        XCTAssertEqual(right.selectedUTF16Range, NSRange(location: 7, length: 1))
        XCTAssertEqual((right.textView.string as NSString).substring(with: right.selectedUTF16Range), "W")

        // A combining mark joins the adjacent base character. The passive
        // caret must land outside the new grapheme.
        XCTAssertTrue(right.selectUTF16Range(NSRange(location: 1, length: 0)))
        left.textView.insertText("\u{0301}", replacementRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(right.selectedUTF16Range, NSRange(location: 2, length: 0))
    }

    @MainActor
    func testUndoAndRedoSurviveClosingTheOriginatingPane() async throws {
        let fixture = try makePanes(text: "package test\n")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let storage = try XCTUnwrap(left.textView.textStorage)
        let undo = try XCTUnwrap(left.textView.undoManager)
        XCTAssertTrue(right.textView.undoManager === undo)

        left.textView.insertText("var x = 1\n", replacementRange: NSRange(location: 13, length: 0))
        documents.updatePaneTree { $0.closePane(fixture.leftID) }
        left.detachDocument()
        XCTAssertEqual(storage.layoutManagers.count, 1)

        right.textView.undoManager?.undo()
        XCTAssertEqual(right.textView.string, "package test\n")
        right.textView.undoManager?.redo()
        XCTAssertEqual(right.textView.string, "package test\nvar x = 1\n")
        XCTAssertEqual(documents.document(id: id)?.revision, 3)
    }

    @MainActor
    func testWrappedPanesKeepIndependentWidthsAndScrollOrigins() async throws {
        let line = "var longLine = \"\(String(repeating: "abc ", count: 25))\"\n"
        let fixture = try makePanes(text: String(repeating: line, count: 100))
        let (left, right) = (fixture.left, fixture.right)
        for (editor, width) in [(left, 300.0), (right, 680.0)] {
            editor.view.frame = NSRect(x: 0, y: 0, width: width, height: 195)
            editor.view.layoutSubtreeIfNeeded()
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let narrow = try XCTUnwrap(left.textView.textContainer)
        let wide = try XCTUnwrap(right.textView.textContainer)
        XCTAssertLessThan(narrow.containerSize.width, wide.containerSize.width)
        let target = NSRange(location: line.utf16.count * 8, length: 1)
        left.textView.layoutManager?.ensureLayout(forCharacterRange: target)
        left.textView.scrollRangeToVisible(target)
        XCTAssertGreaterThan(left.scrollView.contentView.bounds.minY, 0)
        XCTAssertEqual(right.scrollView.contentView.bounds.minY, 0)
        XCTAssertEqual(right.selectedUTF16Range, NSRange(location: 0, length: 0))
    }

    @MainActor
    func testMarkedTextCommitsOneRevisionAndUndoesAsOneEdit() async throws {
        let fixture = try makePanes(text: "name = ")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let caret = NSRange(location: 7, length: 0)
        let marked = NSRange(location: NSNotFound, length: 0)
        XCTAssertTrue(left.selectUTF16Range(caret))
        left.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: marked)
        XCTAssertTrue(left.textView.hasMarkedText())
        XCTAssertEqual(right.textView.string, "name = n")
        XCTAssertEqual(documents.document(id: id)?.revision, 0)

        left.textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: marked)
        left.textView.insertText("你", replacementRange: marked)
        XCTAssertEqual(right.textView.string, "name = 你")
        XCTAssertEqual(documents.document(id: id)?.content, "name = 你")
        XCTAssertEqual(documents.document(id: id)?.revision, 1)
        right.textView.undoManager?.undo()
        XCTAssertEqual(left.textView.string, "name = ")
    }

    @MainActor
    func testExternalRevisionKeepsStorageAndRebasesPeers() async throws {
        let fixture = try makePanes(text: "first\r\n🙂 last")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let storage = try XCTUnwrap(right.textView.textStorage)
        left.textView.insertText("!", replacementRange: NSRange(location: 14, length: 0))
        XCTAssertTrue(try XCTUnwrap(right.textView.undoManager).canUndo)
        XCTAssertTrue(right.selectUTF16Range(NSRange(location: 7, length: 2)))

        documents.updateContent(id: id, content: "new\r\nfirst\r\n🙂 last!")
        XCTAssertTrue(left.textView.textStorage === storage && right.textView.textStorage === storage)
        XCTAssertEqual(left.textView.string, "new\r\nfirst\r\n🙂 last!")
        XCTAssertEqual(right.selectedUTF16Range, NSRange(location: 12, length: 2))
        XCTAssertFalse(try XCTUnwrap(right.textView.undoManager).canUndo)
        right.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        right.textView.undoManager?.undo()
        XCTAssertEqual(left.textView.string, "new\r\nfirst\r\n🙂 last!")
    }

    @MainActor
    func testFormatterEditToHiddenTabUsesTheSharedUndoHistory() async throws {
        let fixture = try makePanes(text: "var x=1")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let storage = try XCTUnwrap(right.textView.textStorage)
        let rightID = documents.paneTree.focusedPaneID
        documents.newDocument(in: fixture.leftID)
        documents.newDocument(in: rightID)
        XCTAssertTrue(storage.layoutManagers.isEmpty)

        let edits = [EditorTextEdit(range: NSRange(location: 5, length: 1), newText: " = ")]
        XCTAssertTrue(left.applyTextEdits(edits, to: id, revision: 0, actionName: "Format"))
        documents.selectDocument(id: id, in: rightID)
        XCTAssertTrue(right.textView.textStorage === storage)
        XCTAssertEqual(right.textView.string, "var x = 1")
        right.textView.undoManager?.undo()
        XCTAssertEqual(right.textView.string, "var x=1")
    }

    @MainActor
    func testAdjacentTypingCoalescesUntilEditorChanges() async throws {
        let fixture = try makePanes(text: "x")
        let (left, right) = (fixture.left, fixture.right)
        left.textView.insertText("y", replacementRange: NSRange(location: 1, length: 0))
        left.textView.insertText("z", replacementRange: NSRange(location: 2, length: 0))
        right.textView.insertText("!", replacementRange: NSRange(location: 3, length: 0))

        right.textView.undoManager?.undo()
        XCTAssertEqual(left.textView.string, "xyz")
        right.textView.undoManager?.undo()
        XCTAssertEqual(left.textView.string, "x")
        right.textView.undoManager?.redo()
        XCTAssertEqual(left.textView.string, "xyz")
    }

    @MainActor
    func testSynchronousExternalRevisionDuringEditNotificationWins() async throws {
        let fixture = try makePanes(text: "first")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        let subscription = fixture.events.subscribe {
            if case .documentContentChanged(id, 1) = $0 {
                documents.updateContent(id: id, content: "external 🙂")
            }
        }
        defer { fixture.events.unsubscribe(subscription) }
        left.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(documents.document(id: id)?.revision, 2)
        XCTAssertEqual(left.textView.string, "external 🙂")
        XCTAssertEqual(right.textView.string, "external 🙂")
        XCTAssertFalse(try XCTUnwrap(right.textView.undoManager).canUndo)
    }

    @MainActor
    func testExternalReloadClearsMarkedRangesBeforeReplacingText() async throws {
        let fixture = try makePanes(text: "name = ")
        let (left, right, documents, id) = (fixture.left, fixture.right, fixture.documents, fixture.id)
        XCTAssertTrue(left.selectUTF16Range(NSRange(location: 7, length: 0)))
        left.textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                    replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(left.textView.hasMarkedText())

        documents.updateContent(id: id, content: "x")
        XCTAssertFalse(left.textView.hasMarkedText())
        XCTAssertEqual(right.textView.string, "x")
        XCTAssertEqual(documents.document(id: id)?.revision, 1)

        left.textView.insertText("🙂", replacementRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(right.textView.string, "x🙂")
        XCTAssertEqual(documents.document(id: id)?.revision, 2)
    }

    @MainActor
    private func makePanes(text: String) throws -> (
        left: EditorViewController, right: EditorViewController, documents: DocumentStore,
        id: DocumentID, leftID: PaneID, events: EventBus
    ) {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let url = directory.appendingPathComponent("test.go")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let id = try documents.openFile(url: url, inNewTab: true).id
        let leftID = documents.paneTree.focusedPaneID
        documents.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let left = EditorViewController(documents: documents, events: events, paneID: leftID, presentations: presentations)
        let right = EditorViewController(documents: documents, events: events, paneID: documents.paneTree.focusedPaneID,
                                         presentations: presentations)
        _ = left.view
        _ = right.view
        return (left, right, documents, id, leftID, events)
    }
}
