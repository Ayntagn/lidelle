import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditSyntax
@testable import LiteEditEditor

final class SyntaxPipelineTests: TemporaryDirectoryTestCase {
    @MainActor
    func testTypingKeepsTreeSitterColorAndExactParagraphUntilReparse() async throws {
        let (editor, _, _) = try makeEditor("package sample\nvar value = `prefix\nreturn 42\nsuffix`\n")
        let input = try XCTUnwrap(editor.textView)
        let storage = try XCTUnwrap(input.textStorage)
        await waitForColor(Theme.string, token: "return 42", in: storage)
        let paragraph = try XCTUnwrap(input.defaultParagraphStyle)
        let end = NSMaxRange((storage.string as NSString).range(of: "return 42"))
        input.setSelectedRange(NSRange(location: end, length: 0))
        input.insertText("0", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(color(of: "return", in: storage), Theme.string)
        XCTAssertEqual(input.typingAttributes[.font] as? NSFont, Theme.editorFont)
        XCTAssertEqual(input.typingAttributes[.paragraphStyle] as? NSParagraphStyle, paragraph)
        input.insertText("\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(input.typingAttributes[.font] as? NSFont, Theme.editorFont)
        XCTAssertEqual(input.typingAttributes[.paragraphStyle] as? NSParagraphStyle, paragraph)
        XCTAssertEqual(storage.attribute(.paragraphStyle, at: end + 1, effectiveRange: nil) as? NSParagraphStyle,
                       paragraph)
    }

    @MainActor
    func testForegroundDiffSkipsIdenticalAttributesAndPreservesOverlapPrecedence() {
        let storage = NSTextStorage(string: "abcdefghi", attributes: [.foregroundColor: Theme.foreground])
        let renderer = DecorationRenderer()
        let range = NSRange(location: 0, length: storage.length)
        let syntax: [SyntaxTokenSpan] = [
            .init(range: NSRange(location: 1, length: 7), role: .string),
            .init(range: NSRange(location: 2, length: 4), role: .plain),
            .init(range: NSRange(location: 4, length: 3), role: .number),
        ]
        let semantic: [SemanticTokenSpan] = [.init(range: NSRange(location: 5, length: 2), role: .type)]
        let batch = SyntaxHighlightBatch(range: range, stage: .treeSitter, syntax: syntax, semantic: semantic)
        let edits = AttributeEditRecorder()
        storage.delegate = edits
        renderer.render(in: storage, highlights: batch)
        XCTAssertEqual(edits.ranges.count, 1)
        let expected = [Theme.foreground, Theme.string, Theme.foreground, Theme.foreground, Theme.number,
                        Theme.type, Theme.type, Theme.string, Theme.foreground]
        for (index, color) in expected.enumerated() {
            XCTAssertEqual(storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor, color)
        }
        edits.ranges.removeAll()
        renderer.render(in: storage, highlights: batch)
        XCTAssertTrue(edits.ranges.isEmpty)
        renderer.render(in: storage, highlights: SyntaxHighlightBatch(range: range, stage: .treeSitter,
                                                                     syntax: syntax, semantic: []))
        XCTAssertEqual(edits.ranges, [semantic[0].range])
    }

    @MainActor
    func testStorageEditsRefreshMultilineSyntaxThroughTheNormalEditorEntryPoint() async throws {
        let (editor, documents, id) = try makeEditor(
            "package sample\r\nvar text = `prefix 👩‍💻\r\nreturn 42\r\nsuffix`\r\n"
        )
        let storage = try XCTUnwrap(editor.textView.textStorage)
        await waitForColor(Theme.string, token: "return 42", in: storage)

        let range = (storage.string as NSString).range(of: "42")
        editor.textView.insertText("中文🙂", replacementRange: range)
        XCTAssertEqual(documents.document(id: id)?.revision, 1)
        await waitForColor(Theme.string, token: "return 中文🙂", in: storage)

        let opening = (storage.string as NSString).range(of: "`")
        editor.textView.insertText("0 // ", replacementRange: opening)
        XCTAssertEqual(documents.document(id: id)?.revision, 2)
        await waitForColor(Theme.keyword, token: "return", in: storage)
    }

    @MainActor
    func testSemanticOverlayPaintsOverSyntaxAndExpiresOnAnEdit() async throws {
        let (editor, documents, id) = try makeEditor("package sample\nvar value = `prefix\nreturn 42\nsuffix`\n")
        let storage = try XCTUnwrap(editor.textView.textStorage)
        await waitForColor(Theme.string, token: "return 42", in: storage)
        let token = (storage.string as NSString).range(of: "42")
        let overlay = SemanticTokenSpan(range: token, role: .type)
        editor.setSemanticTokens([overlay], for: id, revision: 0, language: .go)
        XCTAssertEqual(color(of: "42", in: storage), Theme.type)

        editor.textView.insertText("chosen", replacementRange: (storage.string as NSString).range(of: "value"))
        XCTAssertEqual(documents.document(id: id)?.revision, 1)
        editor.setSemanticTokens([overlay], for: id, revision: 0, language: .go)
        await waitForColor(Theme.string, token: "42", in: storage)
    }

    @MainActor
    func testDiagnosticsUnderlineWithoutEditingTextAndExpireWithRevision() async throws {
        let original = "package sample\r\nvar value = 中文🙂\r\n"
        let (editor, documents, id) = try makeEditor(original)
        let storage = try XCTUnwrap(editor.textView.textStorage)
        let layout = try XCTUnwrap(editor.textView.layoutManager)
        let word = (original as NSString).range(of: "中文🙂")
        let selection = NSRange(location: word.location, length: 1)
        XCTAssertTrue(editor.selectUTF16Range(selection))
        let diagnostic = EditorDiagnostic(range: word, severity: .error, message: "Undefined name", source: "gopls")

        editor.setDiagnostics([diagnostic], for: id, revision: 0)

        XCTAssertNotNil(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: word.location, effectiveRange: nil))
        XCTAssertNotNil(layout.temporaryAttribute(.underlineColor, atCharacterIndex: word.location, effectiveRange: nil))
        XCTAssertNil(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: NSMaxRange(word), effectiveRange: nil))
        XCTAssertEqual(storage.string, original)
        XCTAssertEqual(documents.document(id: id)?.revision, 0)
        XCTAssertEqual(editor.selectedUTF16Range, selection)

        editor.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        editor.setDiagnostics([diagnostic], for: id, revision: 0)
        XCTAssertNil(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: word.location + 1, effectiveRange: nil))
    }

    @MainActor
    func testVirtualInlayHintUsesVisibleGlyphsAndPreservesBufferAndSelection() async throws {
        let original = "package sample\r\nvar value = \"中文🙂\"\r\n"
        let (editor, documents, id) = try makeEditor(original)
        editor.view.frame = NSRect(x: 0, y: 0, width: 640, height: 280)
        editor.view.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(editor.textView as? EditorTextView)
        let storage = try XCTUnwrap(textView.textStorage)
        let token = (original as NSString).range(of: "value")
        XCTAssertTrue(editor.selectUTF16Range(token))
        let hint = EditorInlayHint(utf16Offset: NSMaxRange(token), label: "string", kind: .type,
                                  paddingLeft: true, paddingRight: false)

        editor.setInlayHints([hint], for: id, revision: 0)

        let placements = textView.inlayHints.placements(in: textView.visibleRect, textView: textView)
        XCTAssertEqual(placements.map(\.label), ["string"])
        XCTAssertGreaterThan(try XCTUnwrap(placements.first).rect.minY, 12)
        XCTAssertEqual(storage.string, original)
        XCTAssertEqual(documents.document(id: id)?.content, original)
        XCTAssertEqual(documents.document(id: id)?.revision, 0)
        XCTAssertEqual(editor.selectedUTF16Range, token)
        XCTAssertFalse(try XCTUnwrap(textView.undoManager).canUndo)
    }

    @MainActor
    func testInlayAnchorRemainsVisibleWhenALongLineLeavesNoRoomForItsLabel() async throws {
        let original = "package sample\nvar value = \(String(repeating: "0x1234 + ", count: 120))0\n"
        let (editor, _, id) = try makeEditor(original)
        editor.view.frame = NSRect(x: 0, y: 0, width: 360, height: 180)
        editor.view.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(editor.textView as? EditorTextView)
        let layout = try XCTUnwrap(textView.layoutManager)
        let offset = NSMaxRange((original as NSString).range(of: "value"))
        let target = NSRange(location: offset, length: 1)
        layout.ensureLayout(forCharacterRange: target)
        let glyphs = layout.glyphRange(forCharacterRange: target, actualCharacterRange: nil)
        let fragment = layout.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        var viewport = textView.visibleRect
        viewport.size.width = min(viewport.width, fragment.maxX + textView.textContainerOrigin.x)

        editor.setInlayHints([EditorInlayHint(utf16Offset: offset, label: "int", kind: .type)], for: id, revision: 0)

        let placement = try XCTUnwrap(textView.inlayHints.placements(in: viewport, textView: textView).first)
        XCTAssertFalse(placement.rect.intersects(viewport))
        XCTAssertTrue(viewport.intersects(try XCTUnwrap(placement.marker)))
    }

    @MainActor
    func testSaveAsAndCloseDiscardPendingHighlightResults() async throws {
        let (editor, documents, id) = try makeEditor("package sample\nvar text = `prefix\nreturn 42\nend`\n")
        let storage = try XCTUnwrap(editor.textView.textStorage)
        try documents.save(id: id, to: directory.appendingPathComponent("file.txt"))
        let next = documents.newDocument()
        documents.updateContent(id: next.id, content: "return 42")
        documents.closeDocument(id: id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(color(of: "return", in: storage), Theme.foreground)
        XCTAssertEqual(color(of: "return", in: try XCTUnwrap(editor.textView.textStorage)), Theme.foreground)
    }

    @MainActor
    private func makeEditor(_ text: String) throws -> (EditorViewController, DocumentStore, DocumentID) {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let file = directory.appendingPathComponent("file.go")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let document = try documents.openFile(url: file, inNewTab: true)
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        return (editor, documents, document.id)
    }

    @MainActor
    private func waitForColor(
        _ expected: NSColor, token: String, in storage: NSTextStorage,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while color(of: token, in: storage) != expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(color(of: token, in: storage), expected, token, file: file, line: line)
    }

    private func color(of token: String, in storage: NSTextStorage) -> NSColor? {
        let range = (storage.string as NSString).range(of: token)
        guard range.length > 0 else { return nil }
        return storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }
}

@MainActor
private final class AttributeEditRecorder: NSObject, @preconcurrency NSTextStorageDelegate {
    var ranges: [NSRange] = []

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if editedMask.contains(.editedAttributes) { ranges.append(editedRange) }
    }
}
