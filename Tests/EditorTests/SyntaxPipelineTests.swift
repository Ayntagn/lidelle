import AppKit
import XCTest
import LiteEditCore
import LiteEditSyntax
@testable import LiteEditEditor

final class SyntaxPipelineTests: TemporaryDirectoryTestCase {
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
        let (editor, documents, id) = try makeEditor("package sample\nvar value = 42\n")
        let storage = try XCTUnwrap(editor.textView.textStorage)
        await waitForColor(Theme.keyword, token: "var", in: storage)
        let token = (storage.string as NSString).range(of: "42")
        let overlay = SemanticTokenSpan(range: token, role: .type)
        editor.setSemanticTokens([overlay], for: id, revision: 0, language: .go)
        XCTAssertEqual(color(of: "42", in: storage), Theme.type)

        editor.textView.insertText("chosen", replacementRange: (storage.string as NSString).range(of: "value"))
        XCTAssertEqual(documents.document(id: id)?.revision, 1)
        editor.setSemanticTokens([overlay], for: id, revision: 0, language: .go)
        await waitForColor(Theme.number, token: "42", in: storage)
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
