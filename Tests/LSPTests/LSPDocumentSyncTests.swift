import Foundation
import LiteEditCore
@testable import LiteEditLSP
import XCTest

final class LSPDocumentSyncTests: XCTestCase {
    func testDisabledSyncSuppressesOpenChangeSaveAndCloseNotifications() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ignored.ts")
        var document = Document(fileURL: url, content: "let start = 1")
        var sync = LSPDocumentSync()
        sync.options = .init(.integer(0))
        let notify: LSPDocumentSync.Notify = { method, _ in
            XCTFail("Unexpected notification: \(method)")
        }

        _ = try sync.synchronize(document, notify: notify)
        XCTAssertTrue(document.updateContent("let changed = 2"))
        XCTAssertTrue(sync.stage(document))
        try sync.flush(document.id, notify: notify)
        try sync.save(document, notify: notify)
        try sync.close(document.id, notify: notify)
    }

    func testSaveFlushesOnlyLatestStagedRevisionBeforeDidSave() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("main.go")
        let uri = LSPFileURI.encode(url)
        var document = Document(fileURL: url, content: "前🙂\r\n")
        var sync = LSPDocumentSync()
        sync.incremental = true
        sync.includeTextOnSave = true
        var messages: [(method: String, params: JSONValue)] = []
        let notify: LSPDocumentSync.Notify = { messages.append(($0, $1)) }

        _ = try sync.synchronize(document, notify: notify)
        XCTAssertTrue(document.updateContent("第一次编辑\n"))
        let older = document
        XCTAssertTrue(sync.stage(older))
        XCTAssertTrue(document.updateContent("最新🙂\n"))
        XCTAssertTrue(sync.stage(document))
        XCTAssertFalse(sync.stage(older))
        XCTAssertEqual(messages.map(\.method), ["textDocument/didOpen"])
        XCTAssertEqual(messages.first?.params["textDocument"], .object([
            "uri": .string(uri), "languageId": .string("go"), "version": .integer(0), "text": .string("前🙂\r\n"),
        ]))

        try document.save()
        try sync.save(document, notify: notify)
        try sync.flush(document.id, notify: notify)
        try sync.close(document.id, notify: notify)
        XCTAssertEqual(messages.map(\.method), [
            "textDocument/didOpen", "textDocument/didChange", "textDocument/didSave", "textDocument/didClose",
        ])
        let change = try XCTUnwrap(messages.first { $0.method == "textDocument/didChange" }?.params)
        XCTAssertEqual(change["textDocument"], .object(["uri": .string(uri), "version": .integer(2)]))
        XCTAssertEqual(change["contentChanges"], .array([.object([
            "text": .string("最新🙂\n"), "range": .object([
                "start": .object(["line": .integer(0), "character": .integer(0)]),
                "end": .object(["line": .integer(1), "character": .integer(0)]),
            ]),
        ])]))
        XCTAssertEqual(messages.first { $0.method == "textDocument/didSave" }?.params["text"], .string("最新🙂\n"))
        XCTAssertEqual(messages.last?.params, .object(["textDocument": .object(["uri": .string(uri)])]))
    }
}
