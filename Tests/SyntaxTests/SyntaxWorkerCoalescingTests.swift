import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class SyntaxWorkerCoalescingTests: XCTestCase {
    @MainActor
    func testQueuedEditsPublishOnlyTheLatestSnapshot() async throws {
        try await verifyBurst(replaceLastLine: false)
    }

    @MainActor
    func testMissingEditFallsBackToTheLatestDocument() async throws {
        try await verifyBurst(replaceLastLine: true)
    }

    @MainActor
    private func verifyBurst(replaceLastLine: Bool) async throws {
        let queue = DispatchQueue(label: "SyntaxWorkerCoalescingTests")
        let worker = SyntaxWorker(registry: .shared, queue: queue)
        var document = Document(content: "package p\nvar x = \"🙂\"\nvar y = 23\n", language: .go)
        let initial = document
        let initialized = await withCheckedContinuation { reply in
            worker.update(initial, edit: nil, previousHighlightRevision: nil) { reply.resume(returning: $0) }
        }
        _ = try initialized.get()
        let sequential = try TreeSitterDocumentSession(language: .go, content: initial.content, revision: initial.revision,
                                                        registry: .shared)

        queue.suspend()
        let parsed: Result<SyntaxWorker.ParsedSyntax, Error> = await withCheckedContinuation { reply in
            for (key, replacement) in [("🙂", "👩‍💻"), ("👩‍💻", "mixed 中文"), ("mixed", "text")] {
                let content = document.content as NSString
                let range = content.range(of: key)
                let edit = SyntaxEdit(oldRange: range, newRange: NSRange(location: range.location, length: replacement.utf16.count))
                let updated = content.replacingCharacters(in: range, with: replacement)
                XCTAssertTrue(document.updateContent(updated))
                do { _ = try sequential.applyEdit(edit, content: updated, revision: document.revision) }
                catch { XCTFail(error.localizedDescription) }
                worker.update(document, edit: edit, previousHighlightRevision: initial.revision) { result in
                    if !replaceLastLine, key == "mixed" {
                        reply.resume(returning: result)
                    } else {
                        XCTFail("Published a revision the worker had not yet started")
                    }
                }
            }
            if replaceLastLine {
                let content = document.content as NSString
                let range = content.range(of: "var y = 23")
                let updated = content.replacingCharacters(in: range, with: "// last")
                let edit = SyntaxEdit(oldRange: range, newRange: NSRange(location: range.location, length: 7))
                XCTAssertTrue(document.updateContent(updated))
                do { _ = try sequential.applyEdit(edit, content: updated, revision: document.revision) }
                catch { XCTFail(error.localizedDescription) }
                worker.update(document, edit: nil, previousHighlightRevision: initial.revision) { reply.resume(returning: $0) }
            }
            queue.resume()
        }
        let outcome = try parsed.get()
        let latest = try XCTUnwrap(outcome.snapshot.tree)
        let expected = sequential.snapshot()
        let entire = NSRange(location: 0, length: expected.length)
        XCTAssertEqual(latest.text, expected.text)
        XCTAssertEqual(latest.tokens(in: entire), expected.tokens(in: entire))
        XCTAssertEqual(latest.documentSymbols().map(\.name), expected.documentSymbols().map(\.name))
        if replaceLastLine {
            XCTAssertEqual(outcome.damage, [entire])
        } else {
            XCTAssertFalse(outcome.damage.isEmpty)
            XCTAssertTrue(outcome.damage.allSatisfy { NSMaxRange($0) < entire.length })
        }
    }
}
