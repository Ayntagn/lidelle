import AppKit
import XCTest
import LiteEditCore
import LiteEditSyntax
@testable import LiteEditEditor

final class PerformanceBaselineTests: TemporaryDirectoryTestCase {
    private let sampleCount = 9

    @MainActor
    func testOpenAndHighlightViewportIn100000LineFile() async throws {
        let line = "var value = \"中文🙂\"\n"
        let lineCount = 100_000
        let lineLength = line.utf16.count
        let fixture = String(repeating: line, count: lineCount)
        let bytes = Data(fixture.utf8)
        let file = directory.appendingPathComponent("large.go")
        try bytes.write(to: file)

        let firstVisibleOffset = 50_000 * lineLength
        let visibleLength = 40 * lineLength
        let buffer = 3_000
        let viewport = NSRange(location: firstVisibleOffset - buffer, length: visibleLength + 2 * buffer)
        let highlighter = DecorationRenderer(engine: RegexSyntaxEngine.cached(for: .go))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.editorFont,
            .foregroundColor: Theme.foreground,
            .paragraphStyle: NSParagraphStyle.default,
        ]

        var reads: [Double] = []
        var storageCreations: [Double] = []
        var highlights: [Double] = []
        for iteration in 0...sampleCount {
            try autoreleasepool {
                let (document, readTime) = try timed { try Document.open(url: file) }
                let (storage, storageTime) = timed {
                    NSTextStorage(string: document.content, attributes: attributes)
                }
                let (_, highlightTime) = timed { highlight(storage, with: highlighter, range: viewport) }
                if iteration > 0 {
                    reads.append(readTime)
                    storageCreations.append(storageTime)
                    highlights.append(highlightTime)
                } else {
                    XCTAssertEqual(Data(document.content.utf8), bytes)
                    XCTAssertEqual(document.language, .go)
                    XCTAssertEqual(storage.length, lineCount * lineLength)
                    assertColor(Theme.keyword, at: firstVisibleOffset, in: storage)
                    assertColor(Theme.string, at: firstVisibleOffset + 13, in: storage)
                    assertColor(Theme.keyword, at: firstVisibleOffset - lineLength, in: storage)
                    assertColor(Theme.keyword, at: firstVisibleOffset + visibleLength, in: storage)
                    assertColor(Theme.foreground, at: 0, in: storage)
                    assertColor(Theme.foreground, at: (lineCount - 1) * lineLength, in: storage)
                }
            }
        }
        print("BASELINE 100000 lines, \(bytes.count) bytes, \(lineCount * lineLength) UTF-16 units, \(viewport.length) UTF-16 units requested")
        report("Document.open", reads)
        report("NSTextStorage initialization", storageCreations)
        report("Go buffered viewport highlight", highlights)
    }

    @MainActor
    func testRegexConstructionAndHighlightingAcrossLanguages() async {
        let fixtures: [(DocumentLanguage, String, String, NSColor)] = [
            (.go, "var value = \"中文🙂\"\n", "var", Theme.keyword),
            (.swift, "let value: String = \"中文🙂\"\n", "let", Theme.keyword),
            (.markdown, "**中文🙂** and *emphasis*\n", "**中文🙂**", Theme.function),
            (.json, "  {\"text\": \"中文🙂\", \"value\": true},\n", "true", Theme.keyword),
            (.rust, "let value: &str = \"中文🙂\";\n", "let", Theme.keyword),
            (.python, "return '中文🙂', False\n", "return", Theme.keyword),
        ]

        for (language, line, token, color) in fixtures {
            let fixture = String(repeating: line, count: 200)
            let tokenOffset = (fixture as NSString).range(of: token).location
            var constructions: [Double] = []
            var highlights: [Double] = []

            for iteration in 0...sampleCount {
                autoreleasepool {
                    let storage = NSTextStorage(string: fixture)
                    let range = NSRange(location: 0, length: storage.length)
                    let (highlighter, constructionTime) = timed { DecorationRenderer(engine: RegexSyntaxEngine(language: language)) }
                    let (_, highlightTime) = timed { highlight(storage, with: highlighter, range: range) }
                    if iteration > 0 {
                        constructions.append(constructionTime)
                        highlights.append(highlightTime)
                    }

                    XCTAssertEqual(storage.length, line.utf16.count * 200)
                    assertColor(color, at: tokenOffset, in: storage)
                    assertColor(color, at: 199 * line.utf16.count + tokenOffset, in: storage)
                }
            }
            report("\(language.displayName) regex construction", constructions)
            report("\(language.displayName) 200-line highlight (\(fixture.utf16.count) UTF-16 units)", highlights)
        }
    }

    @MainActor
    private func highlight(_ storage: NSTextStorage, with highlighter: DecorationRenderer, range: NSRange) {

        highlighter.render(in: storage, range: range)

    }

    private func assertColor(
        _ color: NSColor, at offset: Int, in storage: NSTextStorage,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor,
                       color, "UTF-16 offset \(offset)", file: file, line: line)
    }

    private func timed<T>(_ operation: () throws -> T) rethrows -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try operation()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return (result, elapsed)
    }

    private func report(_ operation: String, _ timings: [Double]) {
        let sorted = timings.sorted()
        let median = sorted[sorted.count / 2]
        let values = String(format: "median %.3f ms, min %.3f ms, max %.3f ms",
                            median, sorted[0], sorted[sorted.count - 1])
        print("BASELINE \(operation) | \(values) | n=\(sorted.count)")
    }
}
