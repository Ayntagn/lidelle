import AppKit
import LiteEditCore
@testable import LiteEditEditor
import XCTest

final class LargeDocumentLayoutTests: TemporaryDirectoryTestCase {
    private static let row = "token 012345678901234567890123456789\r\n"
    private static let lineCount = 100_000

    @MainActor
    func testInitialRenderAndFarJumpsKeepLayoutSparse() async throws {
        let source = String(repeating: Self.row, count: Self.lineCount)
        let fixture = try open(source)
        defer { fixture.window.close() }
        let editor = fixture.editor
        let layout = try XCTUnwrap(editor.textView.layoutManager)
        let text = try XCTUnwrap(editor.textView as? EditorTextView)
        await nextTurn()
        try render(editor.view)

        XCTAssertTrue(layout.allowsNonContiguousLayout)
        let firstUnlaid = layout.firstUnlaidCharacterIndex()
        XCTAssertGreaterThan(firstUnlaid, 0)
        XCTAssertLessThan(firstUnlaid, 32_768)

        for line in [50_000, 99_500] {
            let offset = (line - 1) * Self.row.utf16.count
            editor.goToLine(line)
            XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: offset, length: 0))
            let fragment = try visibleFragment(at: offset, in: editor)
            try render(editor.view)
            try assertGutter(line: line, fragment: fragment, in: fixture)
            XCTAssertEqual(text.currentLineBand().minY, fragment.minY, accuracy: 1)
            let visible = try XCTUnwrap(editor.visibleCharacters())
            XCTAssertTrue(NSLocationInRange(offset, visible))
            XCTAssertLessThan(visible.length, 4_096)
            XCTAssertLessThan(layout.firstUnlaidCharacterIndex(), 65_536)
        }

        editor.setInlayHints([.init(utf16Offset: 5, label: "offscreen"),
                              .init(utf16Offset: editor.selectedUTF16Range.location + 5, label: "visible")],
                             for: fixture.id, revision: 0)
        XCTAssertEqual(text.inlayHints.placements(in: text.visibleRect, textView: text).map(\.label), ["visible"])

        let clip = editor.scrollView.contentView
        let oldOrigin = clip.bounds.origin
        clip.scroll(to: NSPoint(x: oldOrigin.x, y: oldOrigin.y - 35))
        editor.scrollView.reflectScrolledClipView(clip)
        try render(editor.view)
        let recorded = try XCTUnwrap(editor.viewportState(for: fixture.id))
        let anchor = try XCTUnwrap(recorded.scrollAnchor)
        XCTAssertLessThan(clip.bounds.minY, oldOrigin.y)
        XCTAssertTrue((99_470..<99_500).contains(anchor / Self.row.utf16.count + 1))
        editor.goToLine(1)
        editor.setViewportState(recorded, for: fixture.id)
        await nextTurn()
        let restored = try XCTUnwrap(editor.viewportState(for: fixture.id))
        XCTAssertEqual(restored.scrollAnchor, recorded.scrollAnchor)
        XCTAssertEqual(restored.lineFraction, recorded.lineFraction, accuracy: 0.07)
        XCTAssertEqual(editor.selectedUTF16Range.location, (99_500 - 1) * Self.row.utf16.count)
    }

    @MainActor
    func testRapidTypingPreservesSparseViewportAtTopMiddleAndBottomWithAndWithoutWrapping() async throws {
        let prefix = "    var val"
        let row = prefix + "ue = " + String(repeating: "0 + ", count: 40) + "0\n"
        let header = "func region() {\n"
        let block = header + row + "}\n"
        let blockCount = 800
        let source = String(repeating: block, count: blockCount)

        for wraps in [true, false] {
            let fixture = try open(source, name: "typing-\(wraps).go")
            defer { fixture.window.close() }
            let editor = fixture.editor
            editor.setTextSettings(.init(wrapsLines: wraps))
            let text = try XCTUnwrap(editor.textView as? EditorTextView)
            let layout = try XCTUnwrap(text.layoutManager)
            let clip = editor.scrollView.contentView
            let deadline = ContinuousClock.now + .seconds(3)
            while editor.paneFolds.regions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(editor.paneFolds.regions.count, blockCount)

            // Move from the bottom up so earlier edits cannot change a later test offset.
            for index in [blockCount - 1, blockCount / 2, 0] {
                let offset = index * block.utf16.count + header.utf16.count + prefix.utf16.count
                XCTAssertTrue(editor.selectUTF16Range(NSRange(location: offset, length: 0)))
                try render(editor.view)
                let initialOrigin = clip.bounds.origin
                let initialFragment = try visibleFragment(at: offset, in: editor)
                let initialScreenY = initialFragment.minY - clip.convert(clip.bounds, to: text).minY
                let scenario = "block \(index), wrapping \(wraps)"

                for character in "testing" {
                    text.insertText(String(character), replacementRange: editor.selectedUTF16Range)
                    XCTAssertEqual(clip.bounds.origin.x, initialOrigin.x, accuracy: 0.5, scenario)
                    let fragment = try visibleFragment(at: offset, in: editor)
                    XCTAssertEqual(fragment.minY - clip.convert(clip.bounds, to: text).minY,
                                   initialScreenY, accuracy: 0.5, scenario)
                    XCTAssertEqual(fragment.height, initialFragment.height, accuracy: 0.5, scenario)
                }
                await nextTurn()
                try render(editor.view)
                XCTAssertEqual(editor.selectedUTF16Range.location, offset + 7, scenario)
                XCTAssertEqual(clip.bounds.origin.x, initialOrigin.x, accuracy: 0.5, scenario)
                let fragment = try visibleFragment(at: offset, in: editor)
                XCTAssertEqual(fragment.minY - clip.convert(clip.bounds, to: text).minY,
                               initialScreenY, accuracy: 0.5, scenario)
                XCTAssertTrue(layout.allowsNonContiguousLayout, scenario)
            }
        }
    }

    @MainActor
    func testFoldWrapFindAndEditsAtDistantLines() async throws {
        let midLine = 50_000
        let longLine = 99_500
        var fixtureRows = Array(repeating: Self.row, count: Self.lineCount)
        fixtureRows[midLine - 1] = "section\r\n"
        fixtureRows[midLine] = "    folded 🌿\r\n"
        fixtureRows[midLine + 1] = "    content\r\n"
        fixtureRows[longLine - 1] = String(repeating: "wide ", count: 60) + "unique end\r\n"
        let source = fixtureRows.joined()
        let fixture = try open(source)
        defer { fixture.window.close() }
        let editor = fixture.editor
        await nextTurn()

        // The indentation provider publishes its regions asynchronously for large buffers.
        let foldDeadline = ContinuousClock.now + .seconds(5)
        while editor.paneFolds.regions[midLine] == nil, ContinuousClock.now < foldDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let midOffset = (midLine - 1) * Self.row.utf16.count
        XCTAssertNotNil(editor.paneFolds.regions[midLine])
        editor.goToLine(midLine)
        _ = try visibleFragment(at: midOffset, in: editor)
        editor.toggleFold(at: midLine)
        XCTAssertTrue(editor.paneFolds.isCollapsed(line: midLine))
        XCTAssertTrue(editor.findNext("folded 🌿"))
        let foldedRange = NSRange(location: midOffset + 13, length: 9)
        XCTAssertEqual(editor.selectedUTF16Range, foldedRange)
        XCTAssertFalse(editor.paneFolds.isCollapsed(line: midLine))
        _ = try visibleFragment(at: foldedRange.location, in: editor)

        let longStart = midOffset + fixtureRows[(midLine - 1)..<(longLine - 1)].reduce(0) { $0 + $1.utf16.count }
        editor.goToLine(longLine)
        let first = try visibleFragment(at: longStart, in: editor)
        XCTAssertTrue(editor.findNext("unique end"))
        let lastOffset = longStart + 300
        XCTAssertEqual(editor.selectedUTF16Range, NSRange(location: lastOffset, length: 10))
        XCTAssertGreaterThan(try visibleFragment(at: lastOffset, in: editor).minY, first.minY)

        editor.setTextSettings(.init(wrapsLines: false))
        let unwrapped = try visibleFragment(at: lastOffset, in: editor)
        let text = try XCTUnwrap(editor.textView as? EditorTextView)
        let unwrappedStart = try XCTUnwrap(text.anchorRect(atUTF16Offset: longStart))
        XCTAssertEqual(unwrapped.minY, unwrappedStart.minY, accuracy: 2)
        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.minX, 0)
        editor.setTextSettings(.init(wrapsLines: true))
        XCTAssertEqual(editor.scrollView.contentView.bounds.minX, 0)
        let wrapped = try visibleFragment(at: lastOffset, in: editor)
        XCTAssertGreaterThan(wrapped.minY, try XCTUnwrap(text.anchorRect(atUTF16Offset: longStart)).minY)

        let expected = NSMutableString(string: source)
        for (line, offset, replacement) in [(Self.lineCount, source.utf16.count - Self.row.utf16.count, "終"),
                                            (midLine, midOffset, "中"), (1, 0, "初")] {
            editor.goToLine(line)
            XCTAssertEqual(editor.selectedUTF16Range.location, offset)
            if line == midLine {
                let marked = NSRange(location: NSNotFound, length: 0)
                let revision = fixture.documents.document(id: fixture.id)?.revision
                text.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: marked)
                XCTAssertEqual(text.markedRange(), NSRange(location: offset, length: 5))
                XCTAssertEqual(fixture.documents.document(id: fixture.id)?.revision, revision)
                text.insertText(replacement, replacementRange: marked)
                XCTAssertFalse(text.hasMarkedText())
            } else {
                text.insertText(replacement, replacementRange: editor.selectedUTF16Range)
            }
            expected.insert(replacement, at: offset)
            XCTAssertEqual(editor.selectedUTF16Range.location, offset + 1)
            _ = try visibleFragment(at: offset, in: editor)
            try fixture.documents.save(id: fixture.id)
            XCTAssertEqual(try String(contentsOf: fixture.url, encoding: .utf8), expected as String)
        }

        editor.goToLine(longLine)
        XCTAssertEqual(editor.selectedUTF16Range.location, longStart + 2)
        let reload = NSMutableString(string: expected)
        reload.replaceCharacters(in: NSRange(location: 1, length: 1), with: "T")
        try (reload as String).write(to: fixture.url, atomically: true, encoding: .utf8)
        await fixture.documents.refreshFileFromDisk(id: fixture.id)
        XCTAssertEqual(editor.displayedText, reload as String)
        XCTAssertEqual(editor.selectedUTF16Range.location, longStart + 2)
        _ = try visibleFragment(at: longStart + 2, in: editor)
    }

    @MainActor
    private struct Fixture {
        let documents: DocumentStore
        let id: DocumentID
        let editor: EditorViewController
        let window: NSWindow
        let url: URL
    }

    @MainActor
    private func open(_ source: String, name: String = "large.txt") throws -> Fixture {
        _ = NSApplication.shared
        let url = directory.appendingPathComponent(name)
        try source.write(to: url, atomically: true, encoding: .utf8)
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = try documents.openFile(url: url, inNewTab: true)
        let editor = EditorViewController(documents: documents, events: events)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 210),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor.view
        editor.view.layoutSubtreeIfNeeded()
        return Fixture(documents: documents, id: document.id, editor: editor, window: window, url: url)
    }

    @MainActor
    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    @discardableResult
    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    @MainActor
    private func visibleFragment(at offset: Int, in editor: EditorViewController,
                                 file: StaticString = #filePath, line: UInt = #line) throws -> NSRect {
        let text = try XCTUnwrap(editor.textView, file: file, line: line)
        let layout = try XCTUnwrap(text.layoutManager, file: file, line: line)
        let glyph = layout.glyphIndexForCharacter(at: offset)
        let fragment = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
            .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
        let clip = editor.scrollView.contentView
        let viewport = clip.convert(clip.bounds, to: text)
        XCTAssertFalse(fragment.isEmpty, file: file, line: line)
        XCTAssertGreaterThanOrEqual(fragment.minY, viewport.minY - 1, file: file, line: line)
        XCTAssertLessThanOrEqual(fragment.maxY, viewport.maxY + 1, file: file, line: line)
        return fragment
    }

    @MainActor
    private func assertGutter(line: Int, fragment: NSRect, in fixture: Fixture) throws {
        let editor = fixture.editor
        let gutter = try XCTUnwrap(editor.lineNumbers)
        let bitmap = try render(gutter)
        let y = gutter.convert(NSPoint(x: fragment.maxX, y: fragment.midY), from: editor.textView).y
        let scale = CGFloat(bitmap.pixelsHigh) / gutter.bounds.height
        let row = min(bitmap.pixelsHigh - 1, max(0, Int(y * scale)))
        let ink = (Int(6 * scale)..<bitmap.pixelsWide - Int(7 * scale)).filter {
            bitmap.colorAt(x: $0, y: row) != bitmap.colorAt(x: 1, y: row)
        }
        XCTAssertFalse(ink.isEmpty, "Gutter line number for \(line)")

        // The visible row's context-menu marker must resolve to the same document line.
        gutter.lineChanges = [.init(line: line, endLine: line, kind: .modified)]
        let menu = NSMenu()
        gutter.lineChangeMenu = { $0 == line ? menu : nil }
        let location = gutter.convert(NSPoint(x: gutter.bounds.maxX - 2, y: y), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [],
                                                     timestamp: 0, windowNumber: fixture.window.windowNumber,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        XCTAssertTrue(gutter.menu(for: click) === menu)
    }
}
