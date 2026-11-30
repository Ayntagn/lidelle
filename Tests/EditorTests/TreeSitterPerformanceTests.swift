import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditSyntax
@testable import LiteEditEditor

final class TreeSitterPerformanceTests: XCTestCase {
    @MainActor
    func testParseEditAndQuery100000LineGoFile() async throws {
        // Use the Phase 2 fixture and viewport for the rendering comparison.
        let line = "var value = \"中文🙂\"\n"
        let lineLength = line.utf16.count
        let text = String(repeating: line, count: 100_000)
        let middle = 50_000 * lineLength
        let viewport = (text as NSString).lineRange(for: NSRange(location: middle - 3_000, length: 40 * lineLength + 6_000))
        let literal = NSRange(location: middle + 12, length: 6)
        let replacement = "`新文本👩‍💻`"
        let edit = SyntaxEdit(oldRange: literal, newRange: NSRange(location: literal.location, length: replacement.utf16.count))
        let updated = (text as NSString).replacingCharacters(in: literal, with: replacement)
        let renderer = DecorationRenderer()
        let service = SyntaxService()

        let document = Document(content: text, language: .go)
        var initial: [Double] = []
        var incremental: [Double] = []
        var queries: [Double] = []
        var highlights: [Double] = []
        var fallback: [Double] = []
        for sample in 0...9 {
            try autoreleasepool {
                let (session, initialTime) = try timed {
                    try TreeSitterDocumentSession(language: .go, content: text, revision: 0, registry: .shared)
                }
                let snapshot = session.snapshot()
                let (tokens, queryTime) = timed { snapshot.tokens(in: viewport) }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: Theme.editorFont, .foregroundColor: Theme.foreground, .paragraphStyle: NSParagraphStyle.default,
                ]
                let storage = NSTextStorage(string: text, attributes: attributes)
                let (_, paintTime) = timed {
                    let batch = SyntaxHighlightBatch(range: viewport, stage: .treeSitter,
                                                     syntax: snapshot.tokens(in: viewport), semantic: [])
                    renderer.render(in: storage, highlights: batch)
                }
                let fallbackStorage = NSTextStorage(string: text, attributes: attributes)
                let (_, fallbackTime) = timed {
                    renderer.render(in: fallbackStorage, highlights: service.highlights(for: document, in: viewport))
                }
                let (changes, incrementalTime) = try timed { try session.applyEdit(edit, content: updated, revision: 1) }
                if sample > 0 {
                    initial.append(initialTime)
                    incremental.append(incrementalTime)
                    queries.append(queryTime)
                    highlights.append(paintTime)
                    fallback.append(fallbackTime)
                } else {
                    XCTAssertTrue(tokens.contains {
                        $0.role == .keyword && $0.range == NSRange(location: middle, length: 3)
                    })
                    XCTAssertTrue(tokens.allSatisfy { NSIntersectionRange($0.range, viewport).length > 0 })
                    XCTAssertTrue(changes.allSatisfy { NSMaxRange($0) <= middle + lineLength * 2 })
                    let updatedTokens = session.snapshot().tokens(in: viewport)
                    XCTAssertTrue(updatedTokens.contains { $0.role == .string && $0.range == edit.newRange })
                    XCTAssertEqual(storage.attribute(.foregroundColor, at: middle, effectiveRange: nil) as? NSColor, Theme.keyword)
                    XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.foreground)
                }
            }
        }
        print("PHASE 3 100000 lines, \(text.utf8.count) bytes, \(viewport.length) UTF-16 units after line alignment")
        report("Initial UTF-16 buffer + parse", initial)
        report("Single-line incremental edit + reparse + damage", incremental)
        report("Buffered viewport Tree-sitter query", queries)
        report("Buffered viewport Tree-sitter query + AppKit paint", highlights)
        report("Buffered viewport regex fallback + AppKit paint", fallback)
    }

    private func timed<T>(_ operation: () throws -> T) rethrows -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try operation()
        return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    private func report(_ operation: String, _ timings: [Double]) {
        let sorted = timings.sorted()
        let values = String(format: "median %.3f ms, min %.3f ms, max %.3f ms",
                            sorted[sorted.count / 2], sorted[0], sorted[sorted.count - 1])
        print("PHASE 3 \(operation) | \(values) | n=\(sorted.count)")
    }
}
