import AppKit
import LiteEditCore
@testable import LiteEditEditor
import XCTest

final class ViewportAidsTests: XCTestCase {
    @MainActor
    func testOverviewStorageIsBoundedForLargeFiles() {
        let bar = EditorOverviewBarView(frame: NSRect(x: 0, y: 0, width: 12, height: 90))
        let bins = EditorOverviewBarView.bins(count: bar.pixelCount, lineCount: 100_000,
            changes: [.init(line: 1, endLine: 100_000, kind: .added)], diagnostics: [99_999: .error])
        XCTAssertEqual(bins.count, bar.pixelCount)
        XCTAssertTrue(bins.allSatisfy { $0 & EditorOverviewBarView.added != 0 })
        XCTAssertEqual(bins.last.map { $0 & EditorOverviewBarView.error }, EditorOverviewBarView.error)
    }

    @MainActor
    func testStickyAndActivePairsAreIndependentInSharedPanes() async throws {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Viewport-\(UUID()).go")
        let source = "package p\nfunc first() {\n" + String(repeating: " println(1)\n", count: 20)
            + "}\nfunc second() {\n" + String(repeating: " println(2)\n", count: 20) + "}\n"
        try source.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let doc = try documents.openFile(url: url, inNewTab: true)
        let leftID = documents.paneTree.focusedPaneID
        documents.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let registry = EditorPresentationRegistry(documents: documents, events: events)
        let left = EditorViewController(documents: documents, events: events, paneID: leftID, presentations: registry)
        let right = EditorViewController(documents: documents, events: events, paneID: documents.paneTree.focusedPaneID,
                                         presentations: registry)
        for editor in [left, right] {
            editor.view.frame = NSRect(x: 0, y: 0, width: 460, height: 116)
            editor.view.layoutSubtreeIfNeeded()
        }
        let ns = source as NSString
        let first = ns.range(of: "(1)").location
        let second = ns.range(of: "(2)").location
        let parsed = expectation(description: "Go snapshot")
        // Keep the parser asynchronous and wait on the shared service's revision.
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                if registry.presentation(for: doc).syntax.bracketPair(for: doc, at: first) != nil {
                    parsed.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await fulfillment(of: [parsed], timeout: 2)
        poll.cancel()
        left.scrubOverview(to: 0.25)
        right.scrubOverview(to: 0.75)
        left.textView.setSelectedRange(NSRange(location: first, length: 0))
        right.textView.setSelectedRange(NSRange(location: second, length: 0))
        left.syntaxViewportChanged()
        right.syntaxViewportChanged()

        XCTAssertTrue(left.textView.textStorage === right.textView.textStorage)
        XCTAssertEqual(left.stickyOverlay?.headers.map(\.line), [2])
        XCTAssertEqual(right.stickyOverlay?.headers.map(\.line), [24])
        XCTAssertEqual(left.bracketPair?.opening.location, first)
        XCTAssertEqual(right.bracketPair?.opening.location, second)
        XCTAssertNotNil(left.textView.layoutManager?.temporaryAttribute(.backgroundColor, atCharacterIndex: first,
                                                                        effectiveRange: nil))
        XCTAssertNil(right.textView.layoutManager?.temporaryAttribute(.backgroundColor, atCharacterIndex: first,
                                                                      effectiveRange: nil))
        left.setLineChanges([.init(line: 9, endLine: 12, kind: .modified)], for: doc.id, revision: doc.revision)
        XCTAssertTrue(left.lineNumbers?.hasLineChange(on: 9) == true)
        XCTAssertTrue(left.lineNumbers?.hasLineChange(on: 12) == true)
        XCTAssertFalse(left.lineNumbers?.hasLineChange(on: 13) == true)
        left.setLineChanges([], for: doc.id, revision: doc.revision + 1)
        XCTAssertTrue(left.lineNumbers?.hasLineChange(on: 9) == true)
        documents.updateContent(id: doc.id, content: "// draft\n" + source)
        XCTAssertFalse(left.lineNumbers?.hasLineChange(on: 9) == true)
    }

    @MainActor
    func testTypingKeepsStickyScrollBracketAttributesAndFoldColumnWhileParsing() async throws {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let doc = documents.newDocument()
        documents.setLanguage(.go, for: doc.id)
        let body = (1...60).map { "    println(\($0))\n" }.joined()
        documents.updateContent(id: doc.id, content: "package p\nfunc keep() {\n" + body + "}\n")
        let editor = EditorViewController(documents: documents, events: events)
        editor.view.frame = NSRect(x: 0, y: 0, width: 480, height: 180)
        editor.view.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let layout = try XCTUnwrap(input.layoutManager)
        let offset = (input.string as NSString).range(of: "(31)").location
        for _ in 0..<200 where editor.paneFolds.regions.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        editor.scrubOverview(to: 0.5)
        input.setSelectedRange(NSRange(location: offset, length: 0))
        editor.syntaxViewportChanged()
        editor.view.layoutSubtreeIfNeeded()
        let overlay = try XCTUnwrap(editor.stickyOverlay)
        let height = try XCTUnwrap(editor.stickyHeight?.constant)
        let width = try XCTUnwrap(editor.lineNumbers?.requestedWidth)
        let pair = try XCTUnwrap(editor.bracketPair)
        XCTAssertGreaterThan(width, 48)
        XCTAssertNotNil(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil))

        input.insertText("x", replacementRange: NSRange(location: offset, length: 0))

        // The worker's callback is delivered on the main actor. No await
        // occurs between the native edit and these pending-revision assertions.
        XCTAssertTrue(editor.stickyOverlay === overlay)
        XCTAssertTrue(overlay.superview === editor.view)
        XCTAssertEqual(editor.stickyHeight?.constant, height)
        XCTAssertEqual(editor.lineNumbers?.requestedWidth, width)
        XCTAssertEqual(editor.bracketPair?.opening.location, pair.opening.location + 1)
        XCTAssertEqual(editor.bracketPair?.closing.location, pair.closing.location + 1)
        XCTAssertNotNil(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset + 1, effectiveRange: nil))
        XCTAssertNotNil(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: offset + 1, effectiveRange: nil))
        XCTAssertNil(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil))
    }

    @MainActor
    func testScrubbingLargeDocumentDoesNotMoveCaretAndFindUsesPixelBins() async {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let doc = documents.newDocument()
        documents.updateContent(id: doc.id, content: String(repeating: "unique\n", count: 100_000))
        let editor = EditorViewController(documents: documents, events: events)
        editor.view.frame = NSRect(x: 0, y: 0, width: 520, height: 180)
        editor.view.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let origin = editor.selectedUTF16Range
        editor.scrubOverview(to: 0.75)
        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.minY, 10_000)
        XCTAssertEqual(editor.selectedUTF16Range, origin)
        XCTAssertEqual(editor.countOverviewFind("unique", caseSensitive: true, regex: false), 100_000)
        XCTAssertEqual(editor.overviewBar?.ticks.count, editor.overviewBar?.pixelCount)
        XCTAssertTrue(editor.overviewBar?.ticks.allSatisfy { $0 & EditorOverviewBarView.find != 0 } == true)
        editor.clearOverviewFind()
        XCTAssertTrue(editor.overviewBar?.ticks.allSatisfy { $0 & EditorOverviewBarView.find == 0 } == true)
    }

    @MainActor
    func testDisabledAidsDoNotAllocateOverlays() {
        let events = EventBus()
        let defaults = UserDefaults(suiteName: "ViewportAidsTests.\(UUID())")!
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        for aid in ViewportAid.allCases { settings.setViewportAid(aid, enabled: false) }
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.updateContent(id: document.id, content: "func f() {}")
        let editor = EditorViewController(documents: documents, events: events, settings: settings)
        _ = editor.view
        XCTAssertNil(editor.overviewBar)
        XCTAssertNil(editor.stickyOverlay)
        XCTAssertNil(editor.bracketViewport)
        settings.overviewBarEnabled = true
        XCTAssertNotNil(editor.overviewBar)
    }
}
