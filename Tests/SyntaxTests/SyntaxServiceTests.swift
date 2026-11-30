import Foundation
import XCTest
import LiteEditCore
import LiteEditSyntax

final class SyntaxServiceTests: XCTestCase {
    @MainActor
    func testFallbackPromotesToTreeSitterAndKeepsRevisionScopedSemanticTokens() async throws {
        var document = Document(content: "package p\nvar text = `first\nreturn 42\nlast`\n", language: .go)
        let service = SyntaxService()
        let viewport = (document.content as NSString).range(of: "return 42")
        let semantic = SemanticTokenSpan(range: viewport, role: .type)
        let ready = expectation(description: "Tree-sitter highlights ready")
        service.update(document) { _ in ready.fulfill() }

        let fallback = service.highlights(for: document, in: viewport)
        XCTAssertEqual(fallback.stage, .regex)
        XCTAssertTrue(fallback.syntax.contains { $0.role == .keyword })
        service.setSemanticTokens([semantic], for: document)
        XCTAssertEqual(service.highlights(for: document, in: viewport).semantic, [semantic])

        await fulfillment(of: [ready], timeout: 3)
        let parsed = service.highlights(for: document, in: viewport)
        XCTAssertEqual(parsed.stage, .treeSitter)
        XCTAssertTrue(parsed.syntax.contains { $0.role == .string && NSIntersectionRange($0.range, viewport) == viewport })
        XCTAssertEqual(parsed.semantic, [semantic])

        let previous = document
        let last = (document.content as NSString).range(of: "last")
        XCTAssertTrue(document.updateContent((document.content as NSString).replacingCharacters(in: last, with: "final")))
        let edited = expectation(description: "edited document parsed")
        service.update(document, edit: SyntaxEdit(oldRange: last, newRange: NSRange(location: last.location, length: 5))) {
            _ in edited.fulfill()
        }
        service.setSemanticTokens([semantic], for: previous)
        XCTAssertTrue(service.highlights(for: document, in: viewport).semantic.isEmpty)
        await fulfillment(of: [edited], timeout: 3)
        XCTAssertTrue(service.highlights(for: document, in: viewport).semantic.isEmpty)
    }

    @MainActor
    func testRapidUpdatesDiscardStaleResultsAndCarryForwardDirtyRanges() async throws {
        var document = Document(content: "package p\nvar a = 123\n\nvar b = 456\n", language: .go)
        let service = SyntaxService()
        let initial = expectation(description: "initial parse")
        service.update(document) { _ in initial.fulfill() }
        await fulfillment(of: [initial], timeout: 3)
        service.acknowledgeTreeSitterHighlights(for: document)

        for (from, to) in [("123", "\"abc\""), ("456", "len(s)")] {
            let range = (document.content as NSString).range(of: from)
            XCTAssertTrue(document.updateContent((document.content as NSString).replacingCharacters(in: range, with: to)))
            let edit = SyntaxEdit(oldRange: range, newRange: NSRange(location: range.location, length: to.utf16.count))
            if from == "123" {
                service.update(document, edit: edit) { _ in XCTFail("Stale parse was published") }
            } else {
                let latest = expectation(description: "latest parse")
                let current = document.content as NSString
                service.update(document, edit: edit) { ranges in
                    for token in ["\"abc\"", "len(s)"] {
                        let expected = current.range(of: token)
                        XCTAssertTrue(ranges.contains { NSIntersectionRange($0, expected) == expected })
                    }
                    latest.fulfill()
                }
                await fulfillment(of: [latest], timeout: 3)
            }
        }
        let full = service.highlights(for: document, in: NSRange(location: 0, length: document.content.utf16.count))
        XCTAssertEqual(full.stage, .treeSitter)
        service.invalidate(document.id)
        XCTAssertEqual(service.highlights(for: document, in: full.range).stage, .regex)
    }
}
