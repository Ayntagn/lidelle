import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class SyntaxWorkerCoalescingTests: XCTestCase {
    @MainActor
    func testInvalidatingOneServiceKeepsAnotherServicesQueuedParse() async {
        let queue = DispatchQueue(label: "SyntaxWorkerCoalescingTests.shared")
        let worker = SyntaxWorker(registry: .shared, queue: queue)
        let first = SyntaxService(worker: worker)
        let second = SyntaxService(worker: worker)
        let document = Document(content: "package p\n", language: .go)
        let resumed = expectation(description: "hibernated service reparsed")
        let uninterrupted = expectation(description: "other service parsed")

        queue.suspend()
        first.update(document) { _ in XCTFail("Invalidated parse was published") }
        second.update(document) { _ in uninterrupted.fulfill() }
        first.invalidate(document.id)
        first.update(document) { _ in resumed.fulfill() }
        queue.resume()

        await fulfillment(of: [uninterrupted, resumed], timeout: 3)
        let viewport = NSRange(location: 0, length: 9)
        XCTAssertEqual(first.highlights(for: document, in: viewport).stage, .treeSitter)
        XCTAssertEqual(second.highlights(for: document, in: viewport).stage, .treeSitter)
    }

    func testCancelledSnapshotRequestReturnsWithoutParsing() async {
        let worker = SyntaxWorker(registry: .shared)
        let document = Document(content: "package p\n", language: .go)
        let request = Task {
            try? await Task.sleep(for: .seconds(1))
            return await worker.treeSnapshot(for: document)
        }
        request.cancel()
        let snapshot = await request.value
        XCTAssertNil(snapshot)
    }

    @MainActor
    func testInvalidatingServiceDropsQueuedSymbolParseWhileWorkerIsBusy() async {
        let queue = DispatchQueue(label: "SyntaxWorkerCoalescingTests.symbols")
        let service = SyntaxService(worker: SyntaxWorker(registry: .shared, queue: queue))
        let document = Document(content: "package p\nfunc symbol() {}\n", language: .go)
        let queued = expectation(description: "symbol request suspended")
        let returned = expectation(description: "invalidated request returned")
        queue.suspend()
        let request = Task {
            DispatchQueue.main.async { queued.fulfill() }
            let symbols = await service.documentSymbols(for: document)
            XCTAssertTrue(symbols.isEmpty)
            returned.fulfill()
        }
        await fulfillment(of: [queued], timeout: 3)
        service.invalidate(document.id)
        await fulfillment(of: [returned], timeout: 1)
        queue.resume()
        await request.value
    }

    @MainActor
    func testRemovingAnInFlightParseAllowsTheNextDocumentToPublish() async throws {
        let queue = DispatchQueue(label: "SyntaxWorkerCoalescingTests.cancel")
        let worker = SyntaxWorker(registry: .shared, queue: queue)
        let large = Document(content: "package p\n" + String(repeating: "var x = call(42, \"text\")\n", count: 100_000),
                             language: .go)
        let small = Document(content: "package p\nvar a = 42\n", language: .go)
        let started = expectation(description: "worker queue reached parse")
        queue.suspend()
        queue.async { started.fulfill() }
        worker.update(large, edit: nil, previousHighlightRevision: nil) { _ in
            XCTFail("Published the abandoned parse")
        }
        queue.resume()
        await fulfillment(of: [started], timeout: 3)
        try await Task.sleep(for: .milliseconds(30))
        worker.remove(large.id)

        let outcome = await withCheckedContinuation { reply in
            worker.update(small, edit: nil, previousHighlightRevision: nil) { reply.resume(returning: $0) }
        }
        XCTAssertEqual(try outcome.get().snapshot.tree?.text, small.content as NSString)
    }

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
