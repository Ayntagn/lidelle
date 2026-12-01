import AppKit
import LiteEditCore
@testable import LiteEditEditor
@testable import LiteEditSyntax
import XCTest

final class PresentationMemoryTests: TemporaryDirectoryTestCase {
    @MainActor
    func testTenTabsKeepRecentSyntaxAndRestoreAnOlderDirtyTab() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let editor = EditorViewController(documents: documents, events: events, presentations: presentations)
        editor.view.frame = NSRect(x: 0, y: 0, width: 600, height: 180)
        editor.view.layoutSubtreeIfNeeded()

        let source = "package p\nfunc example() {\n" + String(repeating: "    println(42)\n", count: 100) + "}\n"
        var tabs: [(DocumentID, SyntaxService)] = []
        weak var oldClean: DocumentPresentation?
        var oldUndo: UndoManager?
        var scrollY: CGFloat = 0
        let caret = NSRange(location: 35, length: 0)

        for index in 0..<10 {
            let file = directory.appendingPathComponent("tab\(index).go")
            try source.write(to: file, atomically: true, encoding: .utf8)
            let document = try documents.openFile(url: file, inNewTab: true)
            let presentation = try XCTUnwrap(editor.documentPresentation)
            if index == 0 {
                await restoreViewport()
                editor.textView.insertText("// local edit\n", replacementRange: NSRange(location: 0, length: 0))
                oldUndo = editor.textView.undoManager
                editor.textView.setSelectedRange(caret)
                let input = try XCTUnwrap(editor.textView as? EditorTextView)
                let middle = try XCTUnwrap(input.anchorRect(atUTF16Offset: 800))
                editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: middle.minY))
                scrollY = editor.scrollView.contentView.bounds.minY
                XCTAssertGreaterThan(scrollY, 0)
            } else if index == 1 {
                oldClean = presentation
            }
            tabs.append((document.id, presentation.syntax))
            let current = try XCTUnwrap(documents.document(id: document.id))
            try await waitForTreeSitter(presentation.syntax, document: current)
        }

        let stages = try tabs.map { id, syntax in stage(of: syntax, document: try XCTUnwrap(documents.document(id: id))) }
        XCTAssertEqual(stages, Array(repeating: .regex, count: 7) + [.treeSitter, .treeSitter, .treeSitter])
        XCTAssertTrue(tabs.allSatisfy { $0.1.worker === SyntaxWorker.shared })
        XCTAssertNil(oldClean)
        XCTAssertEqual(documents.documents.count, 10)
        XCTAssertEqual(documents.document(id: tabs[1].0)?.content, source)

        let (firstID, firstSyntax) = tabs[0]
        documents.selectDocument(id: firstID)
        await restoreViewport()
        let edited = try XCTUnwrap(documents.document(id: firstID))
        XCTAssertTrue(edited.isModified)
        XCTAssertEqual(editor.textView.string, "// local edit\n" + source)
        XCTAssertEqual(editor.selectedUTF16Range, caret)
        XCTAssertEqual(editor.scrollView.contentView.bounds.minY, scrollY, accuracy: 1)
        XCTAssertTrue(editor.textView.undoManager === oldUndo)
        try await waitForTreeSitter(firstSyntax, document: edited)
        editor.textView.undoManager?.undo()
        XCTAssertEqual(editor.textView.string, source)
        editor.textView.undoManager?.redo()
        XCTAssertEqual(editor.textView.string, "// local edit\n" + source)
    }

    @MainActor
    func testMemoryPressureKeepsReviewSyntaxAndCleanUndoHistory() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let editor = EditorViewController(documents: documents, events: events, presentations: presentations)
        let review = editor.makeBoundEditor()
        _ = editor.view

        let reviewed = try openGoFile("reviewed.go", documents: documents)
        review.bindReviewDocument(reviewed)
        let reviewSyntax = try XCTUnwrap(review.documentPresentation?.syntax)
        try await waitForTreeSitter(reviewSyntax, document: reviewed)

        let edited = try openGoFile("edited.go", documents: documents)
        let undo = try XCTUnwrap(editor.textView.undoManager)
        editor.textView.insertText("// draft\n", replacementRange: NSRange(location: 0, length: 0))
        undo.undo()
        XCTAssertFalse(try XCTUnwrap(documents.document(id: edited.id)).isModified)
        XCTAssertTrue(undo.canRedo)
        let editedSyntax = try XCTUnwrap(editor.documentPresentation?.syntax)

        _ = try openGoFile("clean.go", documents: documents)
        let cleanPresentation = { [weak presentation = editor.documentPresentation] in presentation }
        let visible = try openGoFile("visible.go", documents: documents)
        let visibleSyntax = try XCTUnwrap(editor.documentPresentation?.syntax)
        try await waitForTreeSitter(visibleSyntax, document: visible)

        presentations.trimInactivePresentations(keepingRecentInactive: 0)
        XCTAssertNil(cleanPresentation())
        XCTAssertEqual(stage(of: reviewSyntax, document: reviewed), .treeSitter)
        XCTAssertEqual(stage(of: visibleSyntax, document: visible), .treeSitter)
        XCTAssertEqual(stage(of: editedSyntax, document: try XCTUnwrap(documents.document(id: edited.id))), .regex)

        review.disposeBoundEditor()
        presentations.trimInactivePresentations(keepingRecentInactive: 0)
        XCTAssertEqual(stage(of: reviewSyntax, document: reviewed), .regex)
        documents.selectDocument(id: edited.id)
        XCTAssertTrue(editor.textView.undoManager === undo)
        undo.redo()
        XCTAssertEqual(editor.textView.string, "// draft\npackage p\n")
    }

    @MainActor
    func testOversizedRecentSyntaxHibernatesAndKeepsDirtyUndo() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let editor = EditorViewController(documents: documents, events: events, presentations: presentations)
        _ = editor.view

        let source = "package p\n" + String(repeating: "var x = example(42, \"text\")\n", count: 12_000)
        let large = try openGoFile("large.go", documents: documents, content: source)
        let syntax = try XCTUnwrap(editor.documentPresentation?.syntax)
        editor.textView.insertText("// draft\n", replacementRange: NSRange(location: 0, length: 0))
        let dirty = try XCTUnwrap(documents.document(id: large.id))
        let undo = try XCTUnwrap(editor.textView.undoManager)
        XCTAssertTrue(dirty.isModified)
        try await waitForTreeSitter(syntax, document: dirty)

        let small = try openGoFile("small.go", documents: documents)
        let smallSyntax = try XCTUnwrap(editor.documentPresentation?.syntax)
        try await waitForTreeSitter(smallSyntax, document: small)
        XCTAssertEqual(stage(of: syntax, document: dirty), .regex)

        documents.selectDocument(id: large.id)
        XCTAssertEqual(editor.textView.string, "// draft\n" + source)
        XCTAssertTrue(editor.textView.undoManager === undo)
        try await waitForTreeSitter(syntax, document: dirty)
        undo.undo()
        XCTAssertEqual(editor.textView.string, source)
        XCTAssertEqual(stage(of: smallSyntax, document: small), .treeSitter)
    }

    @MainActor
    func testInactiveSyntaxSharesTheAggregateByteBudget() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let owner = EditorViewController(documents: documents, events: events, presentations: presentations)
        var visible: [EditorViewController] = []
        var parsed: [(Document, SyntaxService)] = []

        let source = "package p\n" + String(repeating: "var x = example(42, \"text\")\n", count: 2_300)
        for index in 0..<3 {
            let document = try openGoFile("budget\(index).go", documents: documents, content: source)
            let (editor, syntax) = try autoreleasepool {
                let editor = owner.makeBoundEditor()
                editor.bindReviewDocument(document)
                return (editor, try XCTUnwrap(editor.documentPresentation?.syntax))
            }
            visible.append(editor)
            try await waitForTreeSitter(syntax, document: document)
            parsed.append((document, syntax))
        }
        let isStillAttached = visible.map { editor in { [weak editor] in editor?.presentedDocumentID != nil } }
        visible.removeAll()
        for _ in 0..<100 where isStillAttached.contains(where: { $0() }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(isStillAttached.contains(where: { $0() }))

        presentations.trimInactivePresentations(keepingRecentInactive: 3)

        XCTAssertEqual(parsed.map { stage(of: $0.1, document: $0.0) }, [.regex, .treeSitter, .treeSitter])
    }

    @MainActor
    func testAnEvictedBufferStillRebasesItsCaretOnExternalChanges() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let editor = EditorViewController(documents: documents, events: events, presentations: presentations)
        _ = editor.view
        let hidden = try openGoFile("hidden.go", documents: documents)
        editor.setCaretOffset(8, for: hidden.id)
        await restoreViewport()

        _ = try openGoFile("visible.go", documents: documents)
        presentations.trimInactivePresentations(keepingRecentInactive: 0)
        documents.updateContent(id: hidden.id, content: "// new\npackage p\n")
        documents.selectDocument(id: hidden.id)
        await restoreViewport()

        XCTAssertEqual(editor.textView.string, "// new\npackage p\n")
        XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: 15, length: 0))
    }

    @MainActor
    private func openGoFile(_ name: String, documents: DocumentStore, content: String = "package p\n") throws -> Document {
        let file = directory.appendingPathComponent(name)
        try content.write(to: file, atomically: true, encoding: .utf8)
        return try documents.openFile(url: file, inNewTab: true)
    }

    @MainActor
    private func restoreViewport() async {
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
    }

    @MainActor
    private func stage(of syntax: SyntaxService, document: Document) -> SyntaxHighlightBatch.Stage {
        syntax.highlights(for: document, in: NSRange(location: 0, length: 9)).stage
    }

    @MainActor
    private func waitForTreeSitter(_ syntax: SyntaxService, document: Document) async throws {
        for _ in 0..<200 {
            if stage(of: syntax, document: document) == .treeSitter { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Tree-sitter did not publish for \(document.displayName)")
    }
}
