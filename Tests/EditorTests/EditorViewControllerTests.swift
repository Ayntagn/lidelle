import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditEditor

final class EditorViewControllerTests: TemporaryDirectoryTestCase {
    @MainActor
    func testSaveAsAutomaticallyRefreshesSyntaxWithoutRebindingStorage() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.updateContent(id: document.id, content: "let value = 42")
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        let storage = try XCTUnwrap(editor.textView.textStorage)

        try documents.save(id: document.id, to: directory.appendingPathComponent("file.swift"))
        XCTAssertTrue(editor.textView.textStorage === storage)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.keyword)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 12, effectiveRange: nil) as? NSColor, Theme.number)

        try documents.save(id: document.id, to: directory.appendingPathComponent("file.txt"))
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.foreground)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 12, effectiveRange: nil) as? NSColor, Theme.foreground)
    }

    @MainActor
    func testMultiCursorBackspaceRemovesWholeZWJEmojiAndCRLF() async {
        let (editor, documents, document) = makeEditor(text: "👩‍💻X|\r\nX")
        editor.textView.setSelectedRange(NSRange(location: 5, length: 1))
        editor.selectAllOccurrences()
        editor.multiEditInsert("Y")
        editor.deleteAtMultiEditCursors(backward: true)
        editor.deleteAtMultiEditCursors(backward: true)

        XCTAssertEqual(editor.textView.string, "|")
        XCTAssertEqual(documents.document(id: document.id)?.content, "|")
        XCTAssertEqual(editor.multiEditCursors.map(\.location), [0, 1])
    }

    @MainActor
    func testMultiCursorForwardDeleteRemovesWholeEmojiAndCRLF() async {
        let (editor, documents, document) = makeEditor(text: "X🙂|X\r\nremaining")
        editor.textView.setSelectedRange(NSRange(location: 0, length: 1))
        editor.selectAllOccurrences()
        editor.multiEditInsert("Y")
        editor.deleteAtMultiEditCursors(backward: false)

        XCTAssertEqual(editor.textView.string, "Y|Yremaining")
        XCTAssertEqual(documents.document(id: document.id)?.content, "Y|Yremaining")
        XCTAssertEqual(editor.multiEditCursors.map(\.location), [1, 3])
    }

    @MainActor
    func testSwitchingTabsClearsMultiCursorModeAndPreservesCachedStorage() async {
        let (editor, documents, first) = makeEditor(text: "X X")
        editor.textView.setSelectedRange(NSRange(location: 0, length: 1))
        editor.selectAllOccurrences()
        XCTAssertEqual(editor.multiEditCursors.count, 2)
        let storage = editor.textView.textStorage

        let second = documents.newDocument()
        documents.updateContent(id: second.id, content: "other")
        XCTAssertTrue(editor.multiEditCursors.isEmpty)
        XCTAssertEqual(editor.textView.selectedRanges.count, 1)
        documents.selectDocument(id: first.id)
        XCTAssertTrue(editor.textView.textStorage === storage)
        XCTAssertTrue(editor.multiEditCursors.isEmpty)
        XCTAssertEqual(editor.textView.string, "X X")
    }

    @MainActor
    func testBackwardRegexFindSelectsPreviousMatchAndWraps() async {
        let (editor, _, _) = makeEditor(text: "Aa1 bb22 cc333")
        editor.textView.setSelectedRange(NSRange(location: 13, length: 0))
        XCTAssertTrue(editor.findPrev("[a-z]{2}\\d+", regex: true))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 4, length: 4))
        XCTAssertTrue(editor.findPrev("[a-z]{2}\\d+", regex: true))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 0, length: 3))
        XCTAssertTrue(editor.findPrev("[a-z]{2}\\d+", regex: true))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 9, length: 5))
    }

    @MainActor
    func testProjectSearchSelectsExactUTF16RangeAcrossCRLFAndCancelsViewportRestore() async {
        let (editor, documents, _) = makeEditor(text: "original")
        let file = documents.newDocument()
        documents.updateContent(id: file.id, content: "prefix\r\n中🙂 launch🙂\r\nend")

        XCTAssertTrue(editor.selectMatch(atLine: 2, range: NSRange(location: 10, length: 2), preview: "中🙂 launch🙂"))
        await Task.yield()
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 18, length: 2))
        XCTAssertEqual((editor.textView.string as NSString).substring(with: editor.textView.selectedRange()), "🙂")
        XCTAssertFalse(editor.selectMatch(atLine: 2, range: NSRange(location: 0, length: 1), preview: "outdated"))
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 18, length: 2))
    }

    @MainActor
    func testExternalEditsTrackSelectionAndUndoAsOneChange() async throws {
        let (editor, documents, document) = makeEditor(text: "中🙂 old\r\nuntouched\r\nold")
        let first = NSRange(location: 4, length: 3)
        let second = NSRange(location: 20, length: 3)
        let selection = NSRange(location: 9, length: 9)
        XCTAssertTrue(editor.selectUTF16Range(selection))
        let edits = [EditorTextEdit(range: second, newText: "新"), EditorTextEdit(range: first, newText: "newName")]

        XCTAssertTrue(editor.applyTextEdits(edits, to: document.id, revision: 1, actionName: "Rename Symbol"))
        XCTAssertEqual(documents.document(id: document.id)?.content, "中🙂 newName\r\nuntouched\r\n新")
        XCTAssertEqual(documents.document(id: document.id)?.revision, 2)
        XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: 13, length: 9))
        XCTAssertFalse(editor.applyTextEdits(edits, to: document.id, revision: 1, actionName: "Rename Symbol"))

        let undo = try XCTUnwrap(editor.textView.undoManager)
        undo.undo()
        XCTAssertEqual(documents.document(id: document.id)?.content, "中🙂 old\r\nuntouched\r\nold")
    }

    @MainActor
    private func makeEditor(text: String) -> (EditorViewController, DocumentStore, Document) {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.updateContent(id: document.id, content: text)
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        return (editor, documents, document)
    }
}

extension EditorViewControllerTests {
    @MainActor
    func testMultiCursorUndoStaysWithTheDocumentAcrossTabSwitches() async throws {
        let (editor, documents, first) = makeEditor(text: "X🙂 X🙂")
        editor.textView.setSelectedRange(NSRange(location: 0, length: 1))
        editor.selectAllOccurrences()
        editor.multiEditInsert("Y")
        let undoManager = try XCTUnwrap(editor.textView.undoManager)
        XCTAssertTrue(undoManager.canUndo)
        let second = documents.newDocument()
        XCTAssertFalse(try XCTUnwrap(editor.textView.undoManager).canUndo)

        documents.selectDocument(id: first.id)
        XCTAssertTrue(editor.textView.undoManager === undoManager)
        undoManager.undo()
        XCTAssertEqual(documents.document(id: first.id)?.content, "X🙂 X🙂")
        XCTAssertEqual(documents.document(id: second.id)?.content, "")
    }

    @MainActor
    func testDeferredViewportRestoreSkipsAnEarlierRevision() async {
        let (editor, documents, document) = makeEditor(text: "first\nsecond\nthird")
        editor.setCaretOffset(13, for: document.id)
        editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        editor.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertEqual(documents.document(id: document.id)?.revision, 2)
    }
}

extension EditorViewControllerTests {
    @MainActor
    func testLargeFileRestoresScrollAndCaretWithoutLayingOutTheWholeFile() async throws {
        let line = "let value = 42\n"
        let (editor, documents, document) = makeEditor(text: String(repeating: line, count: 100_000))
        editor.view.frame = NSRect(x: 0, y: 0, width: 800, height: 480)
        editor.view.layoutSubtreeIfNeeded()
        let manager = try XCTUnwrap(editor.textView.layoutManager)
        let container = try XCTUnwrap(editor.textView.textContainer)
        manager.backgroundLayoutEnabled = false
        await flushViewportRestoration()

        let caret = NSRange(location: 25, length: 0)
        let target = NSRange(location: 8_000 * line.utf16.count, length: 1)
        editor.goToLine(8_001)
        manager.ensureLayout(forCharacterRange: target)
        let glyphs = manager.glyphRange(forCharacterRange: target, actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        editor.textView.setSelectedRange(caret)
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: rect.minY))
        let origin = editor.scrollView.contentView.bounds.origin
        XCTAssertGreaterThan(origin.y, 10_000)
        let original = try XCTUnwrap(editor.viewportState(for: document.id))
        XCTAssertNotNil(original.scrollAnchor)

        documents.newDocument()
        await flushViewportRestoration()
        documents.selectDocument(id: document.id)
        await flushViewportRestoration()

        XCTAssertEqual(editor.textView.selectedRange(), caret)
        // Rebinding discards TextKit's estimates for the unlaid prefix.
        // Compare the actual line and fraction rather than its estimated y.
        let restored = try XCTUnwrap(editor.viewportState(for: document.id))
        XCTAssertEqual(restored.scrollAnchor, original.scrollAnchor)
        XCTAssertEqual(restored.lineFraction, original.lineFraction, accuracy: 0.07)
        XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), editor.textView.string.utf16.count)
    }

    @MainActor
    private func flushViewportRestoration() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

extension EditorViewControllerTests {
    @MainActor
    func testTextSettingsUpdateLayoutIndentationAndSyntaxInTheCurrentBuffer() async throws {
        let (editor, documents, document) = makeEditor(text: "let value = 42\n")
        editor.view.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        editor.view.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(editor.textView as? EditorTextView)
        let container = try XCTUnwrap(text.textContainer)
        let storage = try XCTUnwrap(text.textStorage)
        XCTAssertTrue(container.widthTracksTextView)
        editor.setTextSettings(EditorTextSettings(wrapsLines: false, tabWidth: 8, indentWidth: 2))
        XCTAssertFalse(container.widthTracksTextView)
        XCTAssertTrue(editor.scrollView.hasHorizontalScroller)
        let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(paragraph.defaultTabInterval, " ".size(withAttributes: [.font: Theme.editorFont]).width * 8)
        documents.setLanguage(.swift, for: document.id)
        XCTAssertTrue(text.textStorage === storage)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.keyword)
        try documents.save(id: document.id, to: directory.appendingPathComponent("test.txt"))
        XCTAssertEqual(documents.activeDocument?.language, .swift)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.insertTab(nil)
        XCTAssertEqual(text.string, "  let value = 42\n")
        editor.setTextSettings(EditorTextSettings(usesTabs: true))
        XCTAssertTrue(container.widthTracksTextView)
        XCTAssertFalse(editor.scrollView.hasHorizontalScroller)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.insertTab(nil)
        XCTAssertTrue(text.string.hasPrefix("\t  "))
    }

    @MainActor
    func testCurrentLineBandFollowsCaretIncludingTrailingEmptyLine() async throws {
        let (editor, _, _) = makeEditor(text: "first\nsecond\n")
        editor.view.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        editor.view.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(editor.textView as? EditorTextView)
        let container = try XCTUnwrap(text.textContainer)
        text.layoutManager?.ensureLayout(for: container)
        var previousY: CGFloat = 0
        for offset in [0, 6, 13] {
            text.setSelectedRange(NSRange(location: offset, length: 0))
            let band = text.currentLineBand()
            XCTAssertGreaterThan(band.minY, previousY)
            XCTAssertGreaterThan(band.height, 0)
            XCTAssertEqual(band.width, text.bounds.width)
            previousY = band.minY
        }
    }
}
