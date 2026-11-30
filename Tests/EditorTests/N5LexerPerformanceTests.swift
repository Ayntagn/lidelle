import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditSyntax
@testable import LiteEditEditor

extension TreeSitterPerformanceTests {
    @MainActor
    func testN6ResumableLexerQueryAndPaint100000LineFiles() throws {
        let fixtures: [(DocumentLanguage, String, SyntaxTokenRole)] = [
            (.c, "const char *value = \"中文🙂\"; /* value */\r\n", .type),
            (.shell, "echo \"中文🙂 ${USER}\" # value\r\n", .function),
            (.html, "<div class=\"value\">中文🙂</div>\r\n", .attribute),
            (.markdown, "Read [中文🙂](https://example.test) and `code`\r\n", .type),
        ]
        for (language, line, role) in fixtures {
            let text = String(repeating: line, count: 100_000)
            let lineLength = line.utf16.count
            let file = text as NSString
            let sampleLines = [1200, 94001, 33000, 50000, 99000, 1800, 12000, 74000, 43000, 87000]
            let (lexer, scan) = n5Timed {
                ResumableLexerSession(language: language, content: text, revision: 0)
            }
            let session = try XCTUnwrap(lexer)
            let snapshot = session.snapshot()
            let renderer = DecorationRenderer()
            let attributes: [NSAttributedString.Key: Any] = [.font: Theme.editorFont, .foregroundColor: Theme.foreground]
            var timings: [Double] = []
            for (index, sample) in sampleLines.enumerated() {
                try autoreleasepool {
                    let start = sample * lineLength
                    let viewport = file.lineRange(for: NSRange(location: start - 3000, length: 40 * lineLength + 6000))
                    let storage = NSTextStorage(string: text, attributes: attributes)
                    let (tokens, duration) = n5Timed {
                        let tokens = snapshot.tokens(in: viewport)
                        let batch = SyntaxHighlightBatch(range: viewport, stage: .resumableLexer,
                                                         syntax: tokens, semantic: [])
                        renderer.render(in: storage, highlights: batch)
                        return tokens
                    }
                    if index > 0 {
                        timings.append(duration)
                    } else {
                        XCTAssertTrue(tokens.contains { $0.role == role })
                        XCTAssertTrue(tokens.allSatisfy { NSIntersectionRange($0.range, viewport).length > 0 })
                        let span = try XCTUnwrap(tokens.first { $0.role == role })
                        XCTAssertNotEqual(storage.attribute(.foregroundColor, at: span.range.location,
                                                            effectiveRange: nil) as? NSColor, Theme.foreground)
                    }
                }
            }

            let editRange = file.range(of: "中文🙂", options: [], range: NSRange(location: 50_000 * lineLength,
                                                                                 length: lineLength))
            let replacement = "🙂"
            let edit = SyntaxEdit(oldRange: editRange, newRange: NSRange(location: editRange.location,
                                                                        length: replacement.utf16.count))
            let updated = file.replacingCharacters(in: editRange, with: replacement)
            let (damage, editTime) = try n5Timed { try session.applyEdit(edit, content: updated, revision: 1) }
            XCTAssertLessThanOrEqual(damage.length, 64 * lineLength)
            let sorted = timings.sorted()
            let median = sorted[sorted.count / 2]
            print(String(format: "N6 %@ 100000 lines | full scan %.3f ms | incremental edit %.3f ms | viewport query + AppKit paint median %.3f ms, p95 %.3f ms | n=%d",
                         language.displayName, scan, editTime, median, sorted.last ?? 0, sorted.count))
            #if !DEBUG
            XCTAssertLessThanOrEqual(median, 0.70, language.displayName)
            #endif
        }
    }

    private func n5Timed<T>(_ operation: () throws -> T) rethrows -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try operation()
        return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
}
