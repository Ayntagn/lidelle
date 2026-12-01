import AppKit
import LiteEditCore
import XCTest
@testable import LiteEditEditor

final class InlinePredictionTests: XCTestCase {
    @MainActor
    func testDrawingKeepsTextStorageUnchangedAndStartsAtCaret() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        let storage = try XCTUnwrap(input.textStorage)
        let attributed = NSAttributedString(attributedString: storage)
        let prediction = try XCTUnwrap(input.inlinePrediction)
        XCTAssertEqual(prediction.text, "tifyCount")
        input.layoutManager?.ensureLayout(for: try XCTUnwrap(input.textContainer))
        let drawing = try XCTUnwrap(input.inlinePredictionDrawing())
        let caret = try XCTUnwrap(input.anchorRect(atUTF16Offset: prediction.insertionOffset))
        XCTAssertEqual(drawing.rect.minX, caret.minX, accuracy: 0.5)
        let pixels = try XCTUnwrap(input.bitmapImageRepForCachingDisplay(in: input.visibleRect))
        input.cacheDisplay(in: input.visibleRect, to: pixels)
        XCTAssertEqual(storage, attributed)
        XCTAssertEqual(editor.displayedText, "var notifyCount = 1\nvar _ = no")
    }

    @MainActor
    func testTabAcceptsPredictionAsOneUndoAndPreservesIndentOtherwise() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "tifyCount")
        input.insertTab(nil)
        XCTAssertEqual(editor.displayedText, "var notifyCount = 1\nvar _ = notifyCount")
        XCTAssertEqual(input.selectedRange().location, (editor.displayedText as NSString).length)
        XCTAssertNil(input.inlinePrediction)
        XCTAssertEqual(input.undoManager?.undoActionName, "Accept Prediction")
        input.undo(nil)
        XCTAssertEqual(editor.displayedText, "var notifyCount = 1\nvar _ = no")
        input.insertTab(nil)
        XCTAssertEqual(editor.displayedText, "var notifyCount = 1\nvar _ = no    ")
    }

    @MainActor
    func testOptionRightConsumesOneSegmentAndEscapeDoesNotReachOtherLayers() throws {
        let (editor, input, _) = try fixture("var notifyValue_count = 1\nvar _ = no")
        input.insertText("t", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "ifyValue_count")
        let arrow = String(try XCTUnwrap(UnicodeScalar(NSRightArrowFunctionKey)))
        input.keyDown(with: try key(code: 124, characters: arrow, modifiers: .option))
        XCTAssertTrue(editor.displayedText.hasSuffix("notify"))
        XCTAssertEqual(input.inlinePrediction?.text, "Value_count")
        input.keyDown(with: try key(code: 124, characters: arrow, modifiers: .option))
        XCTAssertTrue(editor.displayedText.hasSuffix("notifyValue"))
        XCTAssertEqual(input.inlinePrediction?.text, "_count")

        var legacyCancels = 0
        editor.onCancelLanguageHelp = { legacyCancels += 1; return true }
        input.keyDown(with: try key(code: 53, characters: "\u{1b}"))
        XCTAssertNil(input.inlinePrediction)
        XCTAssertEqual(legacyCancels, 0)
        input.keyDown(with: try key(code: 53, characters: "\u{1b}"))
        XCTAssertEqual(legacyCancels, 1)
    }

    @MainActor
    func testMatchingKeystrokesConsumeTheSamePredictionAcrossRevisions() throws {
        let (editor, input, documents) = try fixture("var notifyCargo = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        let original = try XCTUnwrap(input.inlinePrediction)
        for (letter, suffix) in [("t", "ifyCargo"), ("i", "fyCargo"), ("f", "yCargo")] {
            input.insertText(letter, replacementRange: automatic)
            XCTAssertEqual(input.inlinePrediction?.text, suffix)
            XCTAssertEqual(input.inlinePrediction?.prefixRange.location, original.prefixRange.location)
            XCTAssertEqual(input.inlinePrediction?.insertionOffset, input.selectedRange().location)
            XCTAssertEqual(input.inlinePrediction?.revision, documents.activeDocument?.revision)
        }
        XCTAssertTrue(editor.displayedText.hasSuffix("notif"))
    }

    @MainActor
    func testIMEMarkedTextImmediatelySuppressesPrediction() throws {
        let (_, input, documents) = try fixture("var notifyCount = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        XCTAssertNotNil(input.inlinePrediction)
        let revision = try XCTUnwrap(documents.activeDocument?.revision)
        input.setMarkedText("t", selectedRange: NSRange(location: 1, length: 0), replacementRange: automatic)
        XCTAssertTrue(input.isComposing)
        XCTAssertEqual(documents.activeDocument?.revision, revision)
        XCTAssertNil(input.inlinePrediction)
        input.insertText("t", replacementRange: automatic)
        XCTAssertFalse(input.isComposing)
        XCTAssertNil(input.inlinePrediction)
    }

    @MainActor
    func testSelectedAndMultipleCaretRangesSuppressPrediction() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        XCTAssertNotNil(input.inlinePrediction)
        let caret = input.selectedRange()
        input.setSelectedRange(NSRange(location: caret.location - 1, length: 1))
        XCTAssertNil(input.inlinePrediction)
        input.setSelectedRange(caret)
        input.insertText("t", replacementRange: automatic)
        XCTAssertNotNil(input.inlinePrediction)
        let primary = input.selectedRange()
        editor.setEditingSelections([NSRange(location: 0, length: 0), primary], primary: primary)
        XCTAssertNil(input.inlinePrediction)
    }

    @MainActor
    func testCompletionAndSignatureVisibilitySuppressIndependently() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\nvar _ = n")
        input.insertText("o", replacementRange: automatic)
        XCTAssertNotNil(input.inlinePrediction)
        editor.setInlinePredictionCompletionVisible(true)
        XCTAssertNil(input.inlinePrediction)
        editor.setInlinePredictionSignatureHelpVisible(true)
        editor.setInlinePredictionCompletionVisible(false)
        input.insertText("t", replacementRange: automatic)
        XCTAssertNil(input.inlinePrediction)
        editor.setInlinePredictionSignatureHelpVisible(false)
        input.insertText("i", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "fyCount")
    }

    @MainActor
    func testDoesNotShowGhostOverClosingPunctuation() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\ncall(n)")
        input.setSelectedRange(NSRange(location: (input.string as NSString).length - 1, length: 0))
        input.insertText("o", replacementRange: automatic)
        XCTAssertNil(input.inlinePrediction)
        XCTAssertTrue(editor.displayedText.hasSuffix("call(no)"))
    }

    @MainActor
    func testTabIndentsWhenRightEdgeLeavesNoSpaceForGhostText() throws {
        let (editor, input, _) = try fixture("var notifyCount = 1\nvar _ = n")
        editor.setTextSettings(EditorTextSettings(wrapsLines: false))
        input.insertText("o", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "tifyCount")
        let drawing = try XCTUnwrap(input.inlinePredictionDrawing())
        var frame = editor.view.frame
        frame.size.width -= input.visibleRect.maxX - drawing.rect.minX - 2
        editor.view.frame = frame
        editor.view.layoutSubtreeIfNeeded()
        XCTAssertNil(input.inlinePredictionDrawing())
        input.insertTab(nil)
        XCTAssertTrue(editor.displayedText.hasSuffix("var _ = no    "))
    }

    @MainActor
    func testSharedPresentationClearsStaleGhostWhenAnotherPaneEdits() throws {
        let (editor, input, documents) = try fixture("var notifyCount = 1\nvar _ = n")
        let peer = editor.makeBoundEditor()
        peer.bindReviewDocument(try XCTUnwrap(documents.activeDocument))
        XCTAssertFalse(peer.isDocumentEditable)
        peer.setReviewReadOnly(false)
        input.insertText("o", replacementRange: automatic)
        XCTAssertNotNil(input.inlinePrediction)
        peer.textView.insertText(" ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertNil(input.inlinePrediction)
        XCTAssertTrue(input.string.hasPrefix(" var notifyCount"))
    }

    @MainActor
    func testRestoredInactiveTabIsSampledWithoutMaterializingItsBuffer() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = (0..<9).map { root.appendingPathComponent("file\($0).go") }
        let saved = DocumentStore(events: EventBus())
        for (index, url) in urls.enumerated() {
            let source = index == 0 ? "func SearchNeighbors() {}\n" + String(repeating: "// marker\n", count: 2_000) :
                index == urls.count - 1 ? "var _ = Sear" : "package example\n"
            try source.write(to: url, atomically: true, encoding: .utf8)
            try saved.openFile(url: url, inNewTab: true)
        }
        let events = EventBus()
        let documents = DocumentStore(events: events)
        documents.restoreSessionLayout(SessionSnapshot(folder: root, files: urls, activeFile: urls.last, cursors: [:],
                                                      windowZoomed: false, layout: saved.makeSessionLayout(caretOffsets: [:])))
        XCTAssertEqual(documents.documents.filter(\.isContentLoaded).count, 1)
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        editor.restoreViewportBeforePresentation()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
        input.insertText("c", replacementRange: automatic)
        for _ in 0..<80 where input.inlinePrediction == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(input.inlinePrediction?.text, "hNeighbors")
        XCTAssertEqual(documents.documents.filter(\.isContentLoaded).count, 1)
    }

    private let automatic = NSRange(location: NSNotFound, length: 0)

    @MainActor
    private func fixture(_ text: String) throws -> (EditorViewController, EditorTextView, DocumentStore) {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        documents.newDocument()
        let document = try XCTUnwrap(documents.activeDocument)
        XCTAssertTrue(documents.updateContent(id: document.id, content: text, baseRevision: document.revision))
        documents.setLanguage(.go, for: document.id)
        let editor = EditorViewController(documents: documents, events: events)
        editor.view.frame = NSRect(x: 0, y: 0, width: 760, height: 460)
        editor.view.layoutSubtreeIfNeeded()
        editor.restoreViewportBeforePresentation()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        input.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        return (editor, input, documents)
    }

    private func key(code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}
