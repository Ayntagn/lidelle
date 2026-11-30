import AppKit
import LiteEditCore
@testable import LiteEditEditor
import XCTest

extension TreeSitterPerformanceTests {
    @MainActor
    func testN5ScrollFoldingAndWhitespace100000LineGoFile() async throws {
        #if DEBUG
        throw XCTSkip("Run the viewport benchmark in release mode.")
        #else
        _ = NSApplication.shared
        let block = "func demo() {\n    _ = value\n    _ = value\n}\n"
        let blockSize = block.utf16.count
        let middle = 12_500 * blockSize
        let source = String(repeating: block, count: 25_000)
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.setLanguage(.go, for: document.id)
        documents.updateContent(id: document.id, content: source)
        let editor = EditorViewController(documents: documents, events: events)
        editor.view.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
        editor.view.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let layout = try XCTUnwrap(input.layoutManager)
        for _ in 0..<200 where editor.paneFolds.regions.isEmpty { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertEqual(editor.paneFolds.regions.count, 25_000)

        let target = NSRange(location: middle, length: 0)
        editor.selectUTF16Range(target)
        layout.ensureLayout(forCharacterRange: NSRange(location: middle, length: blockSize * 30))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 720, pixelsHigh: 640,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        let initialOrigin = editor.scrollView.contentView.bounds.origin
        var scroll: [Double] = []
        var whitespace: [Double] = []
        var folding: [Double] = []
        for sample in 0..<24 {
            let step = CGFloat(sample % 4) * 17
            let start = DispatchTime.now().uptimeNanoseconds
            editor.scrollView.contentView.scroll(to: NSPoint(x: initialOrigin.x, y: initialOrigin.y + step))
            editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
            let viewport = try XCTUnwrap(editor.visibleCharacters())
            XCTAssertLessThan(viewport.length, 3_000)
            let scrolled = DispatchTime.now().uptimeNanoseconds

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            let rect = editor.scrollView.documentVisibleRect
            let transform = NSAffineTransform()
            transform.translateX(by: -rect.minX, yBy: -rect.minY)
            transform.concat()
            let beganDrawing = DispatchTime.now().uptimeNanoseconds
            input.drawWhitespaceAndFolds(in: rect)
            let drawn = DispatchTime.now().uptimeNanoseconds
            NSGraphicsContext.restoreGraphicsState()

            let startedFold = DispatchTime.now().uptimeNanoseconds
            editor.toggleFold(at: 50_001)
            _ = editor.visibleCharacters()
            editor.toggleFold(at: 50_001)
            _ = editor.visibleCharacters()
            let folded = DispatchTime.now().uptimeNanoseconds

            if sample >= 4 {
                scroll.append(Double(scrolled - start) / 1_000_000)
                whitespace.append(Double(drawn - beganDrawing) / 1_000_000)
                folding.append(Double(folded - startedFold) / 2_000_000)
            }
        }
        for (name, timings) in [("real scroll step", scroll), ("default indent guide paint", whitespace),
                                ("single fold/unfold incl. layout", folding)] {
            let median = timings.sorted()[timings.count / 2]
            print(String(format: "N5 100000 Go lines, %@ | median %.3f ms | n=%ld", name, median, timings.count))
        }
        #endif
    }
}
