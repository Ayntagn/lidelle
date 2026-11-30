import AppKit
import LiteEditCore
@testable import LiteEditEditor
import XCTest

final class ViewportClippingTests: XCTestCase {
    @MainActor
    func testGutterOnlyVisitsFragmentsInTheDirtyStrip() throws {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 800))
        text.string = String(repeating: "hello\n", count: 40)
        scroll.documentView = text
        var queried: [Int] = []
        let gutter = LineNumberView(textView: text) { offset in
            queried.append(offset)
            return offset / 6 + 1
        }
        gutter.frame = NSRect(x: 0, y: 0, width: 48, height: 200)
        let layout = try XCTUnwrap(text.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        let offset = 6 * 5
        let glyph = layout.glyphIndexForCharacter(at: offset)
        let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        XCTAssertLessThan(fragment.midY, scroll.contentView.bounds.maxY)

        let bitmap = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        gutter.draw(NSRect(x: 0, y: fragment.midY + text.textContainerOrigin.y, width: 80, height: 1))
        XCTAssertEqual(queried, [offset])
    }

    @MainActor
    func testOversizedDirtyRectKeepsEditorChromeInsideItsBounds() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 48, height: 17)
        let sticky = StickyScrollOverlayView(frame: frame)
        // A narrow split can become smaller than the configured gutter.
        sticky.gutterWidth = 60
        let text = NSTextView(frame: frame)
        let gutter = LineNumberView(textView: text) { _ in 1 }
        gutter.frame = frame
        let overview = EditorOverviewBarView(frame: NSRect(x: 0, y: 0, width: 12, height: 17))

        for chrome in [sticky, gutter, overview] as [NSView] {
            let name = String(describing: type(of: chrome))
            XCTAssertTrue(chrome.clipsToBounds, name)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 170,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            let pane = NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.translateBy(x: 0, y: pane.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            NSColor.magenta.setFill()
            pane.fill()
            let untouched = bitmap.colorAt(x: 0, y: 0)
            chrome.draw(pane)
            NSGraphicsContext.restoreGraphicsState()

            XCTAssertNotEqual(bitmap.colorAt(x: 2, y: 2), untouched, name)
            XCTAssertEqual(bitmap.colorAt(x: 2, y: 18), untouched, name)
            XCTAssertEqual(bitmap.colorAt(x: 2, y: 160), untouched, name)
            XCTAssertEqual(bitmap.colorAt(x: Int(chrome.bounds.maxX) + 2, y: 2), untouched, name)
            if chrome === sticky {
                XCTAssertNotEqual(bitmap.colorAt(x: 2, y: 16), bitmap.colorAt(x: 2, y: 15), "Sticky Scroll hairline")
                XCTAssertEqual(bitmap.colorAt(x: 2, y: 17), untouched, "First pixel below the hairline")
            }
        }
    }

    @MainActor
    func testScrollingGoScopesRendersCodeAndChromeInSingleAndSplitPanes() async throws {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Clipping-\(UUID()).go")
        let source = "package main\n\ntype state struct {\n"
            + (1...40).map { "    field\($0) string\n" }.joined() + "}\n\nfunc example() {\n"
            + (1...40).map { "    println(\($0))\n" }.joined() + "}\n"
        try source.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try documents.openFile(url: url, inNewTab: true)
        let mainID = documents.paneTree.focusedPaneID
        let registry = EditorPresentationRegistry(documents: documents, events: events)
        let main = EditorViewController(documents: documents, events: events, paneID: mainID, presentations: registry)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = main.view

        let sourceText = source as NSString
        let typeBody = sourceText.range(of: "field10").location
        let functionBody = sourceText.range(of: "println(10)").location
        let presentation = registry.presentation(for: document)
        let parsed = expectation(description: "Go scope headers are available")
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                if !presentation.syntax.stickyHeaders(for: document, at: typeBody).isEmpty {
                    parsed.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await fulfillment(of: [parsed], timeout: 2)
        poll.cancel()

        try await assertVisibleCode(in: main, scrollingTo: typeBody, header: 3)

        documents.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let second = EditorViewController(documents: documents, events: events, paneID: documents.paneTree.focusedPaneID,
                                          presentations: registry)
        let split = NSSplitView(frame: window.contentLayoutRect)
        split.isVertical = true
        window.contentView = split
        split.addArrangedSubview(main.view)
        split.addArrangedSubview(second.view)
        split.adjustSubviews()
        split.setPosition(400, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        XCTAssertLessThan(main.view.frame.width, split.bounds.width)
        XCTAssertGreaterThan(second.view.frame.minX, main.view.frame.minX)
        try await assertVisibleCode(in: main, scrollingTo: typeBody, header: 3)
        try await assertVisibleCode(in: second, scrollingTo: functionBody, header: 46)
    }

    @MainActor
    private func assertVisibleCode(in editor: EditorViewController, scrollingTo offset: Int, header: Int) async throws {
        // Give a newly attached pane its initial viewport before scrolling it.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        editor.view.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let target = try XCTUnwrap(input.anchorRect(atUTF16Offset: offset))
        let clip = editor.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: target.minY))
        editor.scrollView.reflectScrolledClipView(clip)
        for _ in 0..<100 {
            if editor.stickyOverlay?.headers.map(\.line) == [header] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        editor.view.layoutSubtreeIfNeeded()

        let sticky = try XCTUnwrap(editor.stickyOverlay, "Expected Go scope at line \(header) after scrolling to \(clip.bounds.minY)")
        let gutter = try XCTUnwrap(editor.lineNumbers)
        let overview = try XCTUnwrap(editor.overviewBar)
        XCTAssertEqual(sticky.headers.map(\.line), [header])
        XCTAssertGreaterThan(sticky.frame.height, 0)
        XCTAssertLessThanOrEqual(sticky.frame.height, 3 * sticky.rowHeight)
        XCTAssertLessThan(sticky.frame.height, clip.bounds.height / 2)
        XCTAssertGreaterThan(clip.bounds.minY, 0)
        XCTAssertFalse(input.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(editor.view.clipsToBounds)
        XCTAssertTrue(editor.scrollView.clipsToBounds)
        XCTAssertTrue(clip.clipsToBounds)

        let view = editor.view
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let body = Int((sticky.frame.maxY + sticky.rowHeight) * scale)..<Int((sticky.frame.maxY + 4 * sticky.rowHeight) * scale)

        func hasInk(in columns: Range<Int>, backgroundX: Int, rows: Range<Int>) -> Bool {
            rows.contains { y in
                let background = bitmap.colorAt(x: backgroundX, y: y)
                return columns.contains { bitmap.colorAt(x: $0, y: y) != background }
            }
        }

        let textLeft = Int(editor.scrollView.frame.minX * scale)
        let headerRows = 0..<Int((sticky.frame.maxY - 1) * scale)
        XCTAssertTrue(hasInk(in: (textLeft + 12)..<(textLeft + 110),
                             backgroundX: Int(view.bounds.midX * scale), rows: headerRows), "Sticky Scroll header glyphs")
        XCTAssertTrue(hasInk(in: (textLeft + 20)..<(textLeft + 130),
                             backgroundX: Int(view.bounds.midX * scale), rows: body), "Go glyphs below Sticky Scroll")
        XCTAssertTrue(hasInk(in: 8..<Int((gutter.frame.maxX - 5) * scale), backgroundX: 1, rows: body),
                      "Gutter line numbers below Sticky Scroll")
        let barLeft = Int(overview.frame.minX * scale)
        XCTAssertTrue(hasInk(in: (barLeft + 3)..<(bitmap.pixelsWide - 2), backgroundX: barLeft,
                             rows: body.lowerBound..<bitmap.pixelsHigh),
                      "Overview viewport indicator below Sticky Scroll")
    }
}
