import AppKit
import LiteEditCore
import XCTest
@testable import LiteEditEditor

final class N5EditingTests: XCTestCase {
    @MainActor
    func testFoldingSharesStorageButCollapsesOnlyOnePane() throws {
        let (first, second, documents) = try editors("header\n    one\n    two\n    three\nafter\n")
        let left = try XCTUnwrap(first.textView.layoutManager)
        let right = try XCTUnwrap(second.textView.layoutManager)
        let revision = documents.activeDocument?.revision
        let after = (first.textView.string as NSString).range(of: "after")
        first.toggleFold()
        left.ensureLayout(forCharacterRange: after)
        right.ensureLayout(forCharacterRange: after)
        XCTAssertTrue(first.paneFolds.isCollapsed(line: 1))
        XCTAssertFalse(second.paneFolds.isCollapsed(line: 1))
        let leftY = left.lineFragmentRect(forGlyphAt: left.glyphIndexForCharacter(at: after.location), effectiveRange: nil).minY
        let rightY = right.lineFragmentRect(forGlyphAt: right.glyphIndexForCharacter(at: after.location), effectiveRange: nil).minY
        XCTAssertLessThan(leftY, rightY)
        XCTAssertEqual(documents.activeDocument?.revision, revision)
        XCTAssertTrue(first.textView.textStorage === second.textView.textStorage)
        first.goToLine(3)
        XCTAssertFalse(first.paneFolds.isCollapsed(line: 1))
        first.goToLine(1)
        first.toggleFold()
        second.textView.insertText("!", replacementRange: NSRange(location: 9, length: 0))
        XCTAssertFalse(first.paneFolds.isCollapsed(line: 1))
    }

    @MainActor
    func testNextAndSkipWrapAndDuplicateInOneSharedUndo() throws {
        let (editor, peer, _) = try editors("foo 🙂\r\nfoo\r\nfoo\r\n")
        editor.addNextOccurrence()
        XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: 0, length: 3))
        editor.addNextOccurrence()
        editor.addNextOccurrence(skipping: true)
        XCTAssertEqual(editor.multiEditCursors.map(\.location), [0, 13])
        editor.duplicateSelectionOrLine(actionName: "Duplicate Line / Selection")
        XCTAssertEqual(peer.textView.string, "foofoo 🙂\r\nfoo\r\nfoofoo\r\n")
        peer.textView.undoManager?.undo()
        XCTAssertEqual(editor.textView.string, "foo 🙂\r\nfoo\r\nfoo\r\n")
    }

    @MainActor
    func testColumnCaretsSnapToWholeGraphemesAndEscapeKeepsPrimary() throws {
        let (editor, _, _) = try editors("a🙂b\r\naxxb\r\n一xy")
        editor.restoreNavigationOffset(3)
        editor.addCursor(direction: 1)
        XCTAssertEqual(editor.multiEditCursors.count, 2)
        let extra = try XCTUnwrap(editor.multiEditCursors.last)
        XCTAssertTrue((6...10).contains(extra.location))
        XCTAssertEqual((editor.textView as? EditorTextView)?.secondaryCarets, [extra])
        editor.exitMultiEdit(collapseSelection: true)
        XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: 3, length: 0))
    }

    @MainActor
    func testSmartSelectionReversesAcrossWordAndQuotedPair() throws {
        let (editor, _, _) = try editors("call(\"some word\")\r\n")
        editor.restoreNavigationOffset(8)
        var ranges = [editor.selectedUTF16Range]
        for _ in 0..<4 {
            editor.expandSelection()
            ranges.append(editor.selectedUTF16Range)
        }
        XCTAssertEqual(Set(ranges).count, 5)
        for expected in ranges.dropLast().reversed() {
            editor.shrinkSelection()
            XCTAssertEqual(editor.selectedUTF16Range, expected)
        }
    }

    @MainActor
    func testWordHighlightsRespectIdentifierBoundariesAndPaneState() throws {
        let (editor, peer, _) = try editors("count counter count _count count2")
        editor.restoreNavigationOffset(1)
        editor.highlightWordOccurrences()
        XCTAssertEqual(editor.occurrenceHighlights.map(\.location), [0, 14])
        XCTAssertTrue(peer.occurrenceHighlights.isEmpty)
        editor.restoreNavigationOffset(6)
        editor.highlightWordOccurrences()
        XCTAssertEqual(editor.occurrenceHighlights.map(\.location), [6])
    }

    func testWhitespaceModesFilterCRLFAndSelectedRuns() {
        let text = "  x \t\r\n" as NSString
        let line = NSRange(location: 0, length: text.length)
        var rendering = EditorViewportWhitespace()
        XCTAssertEqual(rendering.indentation(in: text, line: line), 2)
        func collected(_ selection: IndexSet = []) -> [Int] {
            var offsets: [Int] = []
            rendering.marks(in: text, fragment: line, line: line, selections: selection) { offset, _ in offsets.append(offset) }
            return offsets
        }
        XCTAssertEqual(collected(), [])
        rendering.mode = .trailing
        XCTAssertEqual(collected(), [3, 4])
        rendering.mode = .all
        XCTAssertEqual(collected(), [0, 1, 3, 4, 6])
        rendering.mode = .selection
        XCTAssertEqual(collected(IndexSet(integersIn: 1..<4)), [1, 3])
    }

    @MainActor
    func testASTSelectionCanExpandAcrossPhysicalLinesAndShrink() async throws {
        let (editor, _, documents) = try editors("package main\nfunc thing() {\n    fmt.Println(123)\n}\n")
        let document = try XCTUnwrap(documents.activeDocument)
        documents.setLanguage(.go, for: document.id)
        let text = editor.textView.string as NSString
        let caret = text.range(of: "123").location + 1
        let initial = NSRange(location: caret, length: 0)
        editor.restoreNavigationOffset(caret)
        for _ in 0..<100 where editor.paneFolds.regions.isEmpty { try await Task.sleep(for: .milliseconds(12)) }
        XCTAssertFalse(editor.paneFolds.regions.isEmpty)
        var changed: [NSRange] = []
        while changed.count < 12 {
            let last = editor.selectedUTF16Range
            editor.expandSelection()
            if last == editor.selectedUTF16Range { break }
            changed.append(editor.selectedUTF16Range)
        }
        XCTAssertTrue(changed.contains { text.substring(with: $0).contains("func thing() {\n") })
        for _ in changed { editor.shrinkSelection() }
        XCTAssertEqual(editor.selectedUTF16Range, initial)
    }

    @MainActor
    func testMarkedTextUsesPrimarySelectionAndCommitsOnce() throws {
        let (editor, peer, documents) = try editors("foo foo foo")
        let first = NSRange(location: 0, length: 3)
        let primary = NSRange(location: 4, length: 3)
        editor.setEditingSelections([first, primary], primary: primary)
        let originalRevision = try XCTUnwrap(documents.activeDocument?.revision)
        let automatic = NSRange(location: NSNotFound, length: 0)
        editor.textView.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: automatic)
        XCTAssertTrue(editor.textView.hasMarkedText())
        XCTAssertEqual(documents.activeDocument?.revision, originalRevision)
        editor.textView.insertText("你", replacementRange: automatic)
        XCTAssertEqual(peer.textView.string, "foo 你 foo")
        XCTAssertEqual(documents.activeDocument?.revision, originalRevision + 1)
        peer.textView.undoManager?.undo()
        XCTAssertEqual(editor.textView.string, "foo foo foo")
    }

    @MainActor
    func testColumnDragAndNativeSelectionChangesClearOldEditRanges() throws {
        let (editor, _, documents) = try editors("abcd\nabcd\nabcd")
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let start = try XCTUnwrap(input.anchorRect(atUTF16Offset: 1))
        let end = try XCTUnwrap(input.anchorRect(atUTF16Offset: 13))
        let origin = input.textContainerOrigin
        editor.selectColumn(from: NSPoint(x: start.minX - origin.x, y: start.midY - origin.y),
                            to: NSPoint(x: end.minX - origin.x, y: end.midY - origin.y))
        XCTAssertEqual(editor.multiEditCursors, [1, 6, 11].map { NSRange(location: $0, length: 2) })
        input.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.multiEditCursors.isEmpty)
        input.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(documents.activeDocument?.content, "!abcd\nabcd\nabcd")
    }

    @MainActor
    func testEditorConfigSetsIndentGuidesTabStopsAndCRLFInsertion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try "root = true\n[*]\nindent_style = tab\nindent_size = 6\ntab_width = 4\nend_of_line = crlf\n"
            .write(to: root.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
        let file = root.appendingPathComponent("example.c")
        try "line".write(to: file, atomically: true, encoding: .utf8)
        let events = EventBus()
        let documents = DocumentStore(events: events)
        try documents.openFile(url: file, inNewTab: true)
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        XCTAssertEqual(editor.indentUnit, "\t  ")
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        XCTAssertEqual(input.whitespace.indentWidth, 6)
        XCTAssertEqual(input.whitespace.tabWidth, 4)
        input.insertText("\n", replacementRange: NSRange(location: 4, length: 0))
        XCTAssertEqual(documents.activeDocument?.content, "line\r\n")
    }

    @MainActor
    private func editors(_ source: String) throws -> (EditorViewController, EditorViewController, DocumentStore) {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.updateContent(id: document.id, content: source)
        let registry = EditorPresentationRegistry(documents: documents, events: events)
        let editors = (0..<2).map { _ in
            let editor = EditorViewController(documents: documents, events: events, presentations: registry)
            editor.view.frame = NSRect(x: 0, y: 0, width: 520, height: 300)
            editor.view.layoutSubtreeIfNeeded()
            return editor
        }
        return (editors[0], editors[1], documents)
    }
}
