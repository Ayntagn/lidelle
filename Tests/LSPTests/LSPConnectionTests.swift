import Foundation
import LiteEditCore
@testable import LiteEditLSP
import XCTest

final class LSPConnectionTests: XCTestCase {
    func testFramingBuffersSplitHeaderAndUTF8AndUnpacksMergedMessages() throws {
        let first = Data(#"{"text":"世界🙂"}"#.utf8)
        let second = Data("[]".utf8)
        let third = Data("null".utf8)
        let firstFrame = Data("Content-Length: 21\r\n\r\n".utf8) + first
        let secondFrame = Data("Content-Length: 2\r\n\r\n".utf8) + second
        let thirdFrame = Data("Content-Length: 4\r\n\r\n".utf8) + third
        XCTAssertEqual(JSONRPCFramer.frame(first), firstFrame)

        var framer = JSONRPCFramer()
        for byte in firstFrame.dropLast(3) {
            XCTAssertTrue(try framer.append(Data([byte])).isEmpty)
        }
        let merged = firstFrame.suffix(3) + secondFrame + thirdFrame.prefix(13)
        XCTAssertEqual(try framer.append(merged), [first, second])
        XCTAssertEqual(try framer.append(thirdFrame.dropFirst(13)), [third])
    }

    func testResponsesCorrelateByIDWhenDeliveredInReverse() async throws {
        try await withMockConnection { connection, server in
            async let first: String = connection.request("first", params: .object(["value": .string("中")]))
            async let second: Int = connection.request("second")
            var messages = server.outgoing.makeAsyncIterator()
            let sentFirst = try await messages.next()
            let sentSecond = try await messages.next()
            let sent = try [XCTUnwrap(sentFirst), XCTUnwrap(sentSecond)]
            XCTAssertEqual(Set(sent.compactMap(\.method)), ["first", "second"])
            XCTAssertNotEqual(sent[0].id, sent[1].id)
            XCTAssertEqual(sent.first { $0.method == "first" }?.params, .object(["value": .string("中")]))
            for request in sent.reversed() {
                try server.reply(to: request, with: request.method == "first" ? .string("世界🙂") : .integer(42))
            }

            let values = try await (first, second)
            XCTAssertEqual(values.0, "世界🙂")
            XCTAssertEqual(values.1, 42)
        }
    }

    func testNullResponseDecodesToTypedOptional() async throws {
        try await withMockConnection { connection, server in
            async let result: String? = connection.request("textDocument/hover")
            var messages = server.outgoing.makeAsyncIterator()
            let pending = try await messages.next()
            try server.reply(to: XCTUnwrap(pending), with: .null)
            let value = try await result
            XCTAssertNil(value)
        }
    }

    func testCallHierarchyPreservesItemDataAndDecodesCallSites() async throws {
        try await withMockConnection { connection, server in
            let document = Document(fileURL: URL(fileURLWithPath: "/tmp/世界.go"), content: "// 🙂 call")
            let uri = LSPFileURI.encode(try XCTUnwrap(document.fileURL))
            let position: JSONValue = .object(["line": .integer(0), "character": .integer(6)])
            let range: JSONValue = .object([
                "start": position, "end": .object(["line": .integer(0), "character": .integer(10)]),
            ])
            let item: JSONValue = .object([
                "name": .string("call"), "kind": .integer(12), "uri": .string(uri),
                "detail": .string("test package"), "tags": .array([.integer(1)]),
                "range": range, "selectionRange": range,
                "data": .object(["opaque": .array([.string("世界"), .null, .bool(true)])]),
            ])

            var messages = server.outgoing.makeAsyncIterator()
            async let prepared = connection.prepareCallHierarchy(document: document, offset: 6)
            let didOpen = try await messages.next()
            XCTAssertEqual(didOpen?.method, "textDocument/didOpen")
            let pendingPrepare = try await messages.next()
            let prepare = try XCTUnwrap(pendingPrepare)
            XCTAssertEqual(prepare.method, "textDocument/prepareCallHierarchy")
            XCTAssertEqual(prepare.params, .object(["textDocument": .object(["uri": .string(uri)]), "position": position]))
            try server.reply(to: prepare, with: .array([item]))
            let roots = try await prepared
            let root = try XCTUnwrap(roots.first)
            XCTAssertEqual(root.name, "call")
            XCTAssertEqual(root.detail, "test package")
            XCTAssertEqual(root.tags, [1])

            async let incoming = connection.incomingCalls(item: root)
            let pendingIncoming = try await messages.next()
            let incomingRequest = try XCTUnwrap(pendingIncoming)
            XCTAssertEqual(incomingRequest.method, "callHierarchy/incomingCalls")
            XCTAssertEqual(incomingRequest.params, .object(["item": item]))
            try server.reply(to: incomingRequest, with: .array([.object(["from": item, "fromRanges": .array([range])])]))
            let callers = try await incoming
            XCTAssertEqual(callers.first?.from, root)
            XCTAssertEqual(callers.first?.fromRanges.first?.start, LSPPosition(line: 0, character: 6))

            async let outgoing = connection.outgoingCalls(item: root)
            let pendingOutgoing = try await messages.next()
            let outgoingRequest = try XCTUnwrap(pendingOutgoing)
            XCTAssertEqual(outgoingRequest.method, "callHierarchy/outgoingCalls")
            XCTAssertEqual(outgoingRequest.params, .object(["item": item]))
            try server.reply(to: outgoingRequest, with: .array([.object(["to": item, "fromRanges": .array([range])])]))
            let callees = try await outgoing
            XCTAssertEqual(callees.first?.to, root)
            XCTAssertEqual(callees.first?.fromRanges.first?.end, LSPPosition(line: 0, character: 10))
        }
    }

    func testTypeHierarchyPreservesItemDataAndAcceptsNullChildren() async throws {
        try await withMockConnection { connection, server in
            let document = goDocument()
            let uri = LSPFileURI.encode(try XCTUnwrap(document.fileURL))
            let position: JSONValue = .object(["line": .integer(0), "character": .integer(8)])
            let range: JSONValue = .object(["start": position, "end": position])
            let item: JSONValue = .object([
                "name": .string("Shape"), "kind": .integer(11), "uri": .string(uri),
                "range": range, "selectionRange": range, "data": .string("server continuation"),
            ])

            var messages = server.outgoing.makeAsyncIterator()
            async let prepared = connection.prepareTypeHierarchy(document: document, offset: 8)
            let didOpen = try await messages.next()
            XCTAssertEqual(didOpen?.method, "textDocument/didOpen")
            let pendingPrepare = try await messages.next()
            let prepare = try XCTUnwrap(pendingPrepare)
            XCTAssertEqual(prepare.method, "textDocument/prepareTypeHierarchy")
            XCTAssertEqual(prepare.params, .object(["textDocument": .object(["uri": .string(uri)]), "position": position]))
            try server.reply(to: prepare, with: .array([item]))
            let roots = try await prepared
            let root = try XCTUnwrap(roots.first)
            XCTAssertEqual(root.name, "Shape")
            XCTAssertEqual(root.kind, 11)
            XCTAssertEqual(root.selectionRange.start, LSPPosition(line: 0, character: 8))

            async let supertypes = connection.supertypes(item: root)
            let pendingSupertypes = try await messages.next()
            let supertypeRequest = try XCTUnwrap(pendingSupertypes)
            XCTAssertEqual(supertypeRequest.method, "typeHierarchy/supertypes")
            XCTAssertEqual(supertypeRequest.params, .object(["item": item]))
            try server.reply(to: supertypeRequest, with: .null)
            let parents = try await supertypes
            XCTAssertTrue(parents.isEmpty)

            async let subtypes = connection.subtypes(item: root)
            let pendingSubtypes = try await messages.next()
            let subtypeRequest = try XCTUnwrap(pendingSubtypes)
            XCTAssertEqual(subtypeRequest.method, "typeHierarchy/subtypes")
            XCTAssertEqual(subtypeRequest.params, .object(["item": item]))
            try server.reply(to: subtypeRequest, with: .array([.object([
                "name": .string("Circle"), "kind": .integer(23), "uri": .string(uri),
                "range": range, "selectionRange": range,
            ])]))
            let children = try await subtypes
            XCTAssertEqual(children.map(\.name), ["Circle"])
        }
    }

    func testCancellationUsesRequestIDAndLateResponseLeavesConnectionUsable() async throws {
        try await withMockConnection { connection, server in
            let task = Task { () throws -> String in try await connection.request("wait") }
            defer { task.cancel() }
            var messages = server.outgoing.makeAsyncIterator()
            let pending = try await messages.next()
            let request = try XCTUnwrap(pending)
            let id = try XCTUnwrap(request.id)
            task.cancel()

            let pendingCancellation = try await messages.next()
            let cancellation = try XCTUnwrap(pendingCancellation)
            XCTAssertEqual(cancellation.method, "$/cancelRequest")
            XCTAssertNil(cancellation.id)
            XCTAssertEqual(cancellation.params, .object(["id": id]))
            do {
                _ = try await task.value
                XCTFail("Cancelled request returned a result")
            } catch is CancellationError {
                // A late server result must not resurrect the cancelled request.
            }

            try server.reply(to: request, with: .string("late"))
            async let next: Bool = connection.request("next")
            let pendingNext = try await messages.next()
            let nextRequest = try XCTUnwrap(pendingNext)
            try server.reply(to: nextRequest, with: .bool(true))
            let result = try await next
            XCTAssertTrue(result)
        }
    }

    func testServerRequestsReceiveResponsesWithTheOriginalIDs() async throws {
        try await withMockConnection { _, server in
            try server.deliver(.object([
                "jsonrpc": .string("2.0"), "id": .string("work"),
                "method": .string("window/workDoneProgress/create"),
                "params": .object(["token": .string("indexing")]),
            ]))
            try server.deliver(.object([
                "jsonrpc": .string("2.0"), "id": .integer(3),
                "method": .string("client/registerCapability"),
                "params": .object(["registrations": .array([
                    .object(["id": .string("registry"), "method": .string("workspace/didChangeWatchedFiles")]),
                ])]),
            ]))
            try server.deliver(.object([
                "jsonrpc": .string("2.0"), "id": .string("config"),
                "method": .string("workspace/configuration"),
                "params": .object(["items": .array([
                    .object(["section": .string("gopls")]), .object(["section": .string("other")]),
                ])]),
            ]))

            var messages = server.outgoing.makeAsyncIterator()
            var responses: [String: JSONValue] = [:]
            for _ in 0..<3 {
                let pending = try await messages.next()
                let response = try XCTUnwrap(pending)
                XCTAssertNil(response.method)
                XCTAssertNil(response.error)
                switch response.id {
                case .string(let id): responses[id] = try XCTUnwrap(response.result)
                case .integer(3): responses["register"] = try XCTUnwrap(response.result)
                default: XCTFail("Unexpected response ID \(String(describing: response.id))")
                }
            }
            XCTAssertEqual(responses["work"], .null)
            XCTAssertEqual(responses["register"], .null)
            guard case .array(let configuration) = responses["config"] else {
                return XCTFail("Expected a configuration result per requested section")
            }
            XCTAssertEqual(configuration.count, 2)
        }
    }

    func testWorkspaceApplyEditInvokesCallbackAndRepliesWithItsResult() async throws {
        let receivedEdit = expectation(description: "Workspace edit callback received decoded edit")
        let uri = "file:///workspace/main.go"
        try await withMockConnection(applyEdit: { edit in
            guard let document = try? edit.textDocumentEdits().first,
                  document.textDocument.uri == uri, document.edits.first?.newText == "世界🙂" else {
                return LSPApplyEditResult(applied: false, failureReason: "Unexpected edit")
            }
            receivedEdit.fulfill()
            return LSPApplyEditResult(applied: true)
        }) { _, server in
            try server.deliver(.object([
                "jsonrpc": .string("2.0"), "id": .string("apply-5"), "method": .string("workspace/applyEdit"),
                "params": .object(["edit": .object(["changes": .object([uri: .array([
                    .object(["newText": .string("世界🙂"), "range": .object([
                        "start": .object(["line": .integer(0), "character": .integer(2)]),
                        "end": .object(["line": .integer(0), "character": .integer(2)]),
                    ])]),
                ])])])]),
            ]))
            var messages = server.outgoing.makeAsyncIterator()
            let response = try await messages.next()
            XCTAssertEqual(response?.id, .string("apply-5"))
            XCTAssertEqual(response?.result?["applied"], .bool(true))
            XCTAssertNil(response?.error)
        }
        await fulfillment(of: [receivedEdit], timeout: 2)
    }

    func testNotificationsDispatchDiagnosticsLogsAndProgress() async throws {
        let events = AsyncThrowingStream<LSPServerEvent, Error>.makeStream()
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            events.continuation.finish(throwing: MockServer.Failure.timedOut)
        }
        defer { deadline.cancel() }
        try await withMockConnection(onEvent: { events.continuation.yield($0) }) { _, server in
            let uri = "file:///workspace/main.go"
            let progress: JSONValue = .object([
                "token": .string("indexing"), "value": .object(["kind": .string("end")]),
            ])
            try server.notify("textDocument/publishDiagnostics", params: .object([
                "uri": .string(uri), "version": .integer(7), "diagnostics": .array([]),
            ]))
            try server.notify("window/logMessage", params: .object(["type": .integer(3), "message": .string("Started 世界")]))
            try server.notify("$/progress", params: progress)

            var notifications = events.stream.makeAsyncIterator()
            guard case .diagnostics(let diagnostics) = try await notifications.next() else {
                return XCTFail("Expected a diagnostics event")
            }
            guard case .logMessage(let message) = try await notifications.next() else {
                return XCTFail("Expected a log event")
            }
            guard case .progress(let value) = try await notifications.next() else {
                return XCTFail("Expected a progress event")
            }
            XCTAssertEqual(diagnostics.uri, uri)
            XCTAssertEqual(diagnostics.version, 7)
            XCTAssertTrue(diagnostics.diagnostics.isEmpty)
            XCTAssertEqual(message, "Started 世界")
            XCTAssertEqual(value, progress)
        }
    }

    func testShutdownWaitsForResponseThenSendsExitAndFinishesTransport() async throws {
        try await withMockConnection { connection, server in
            async let shutdown: Void = connection.shutdown()
            var messages = server.outgoing.makeAsyncIterator()
            let pendingRequest = try await messages.next()
            let request = try XCTUnwrap(pendingRequest)
            XCTAssertEqual(request.method, "shutdown")
            try server.reply(to: request, with: .null)

            let pendingExit = try await messages.next()
            let exit = try XCTUnwrap(pendingExit)
            XCTAssertEqual(exit.method, "exit")
            XCTAssertNil(exit.id)
            await shutdown
            let afterExit = try await messages.next()
            XCTAssertNil(afterExit)
        }
    }

    func testUnexpectedEOFEndsTransportAndFailsPendingRequests() async throws {
        try await withMockConnection { connection, server in
            async let result: Int = connection.request("interrupted")
            var messages = server.outgoing.makeAsyncIterator()
            let request = try await messages.next()
            XCTAssertEqual(request?.method, "interrupted")
            server.closeOutput()
            do {
                _ = try await result
                XCTFail("Received an RPC result after server EOF")
            } catch LSPConnectionError.disconnected {
                // Loss of the server stream fails pending work and closes the transport.
            }
            let afterDisconnect = try await messages.next()
            XCTAssertNil(afterDisconnect)
        }
    }

    func testDebouncedChangePublishesTheNewestRevisionInABurst() async throws {
        try await withMockConnection { connection, server in
            var document = goDocument()
            try await connection.open(document)
            var messages = server.outgoing.makeAsyncIterator()
            let opened = try await messages.next()
            XCTAssertEqual(opened?.method, "textDocument/didOpen")

            for content in ["package first\n", "package second\n", "package final\n"] {
                XCTAssertTrue(document.updateContent(content))
                await connection.change(document)
            }

            let change = try await messages.next()
            XCTAssertEqual(change?.method, "textDocument/didChange")
            XCTAssertEqual(change?.params?["textDocument"]?["version"], .integer(3))
            XCTAssertEqual(change?.params?["contentChanges"], .array([.object(["text": .string("package final\n")])]))
        }
    }

    @MainActor
    func testSharedGoDocumentUsesOneConnectionLifecycleUntilItsFinalTabCloses() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let url = try XCTUnwrap(goDocument().fileURL)
        try "package shared\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        var pending: [EditorEvent] = []
        let token = events.subscribe { pending.append($0) }
        defer { events.unsubscribe(token) }

        try await withMockConnection { connection, server in
            // Mirror document lifecycle and focus-driven synchronization through
            // the real connection, then fence each batch in its outgoing queue.
            @MainActor func publish(barrier: Bool = true) async throws {
                let batch = pending
                pending.removeAll()
                for event in batch {
                    switch event {
                    case .documentOpened(let id):
                        if let document = store.document(id: id) { try await connection.open(document) }
                    case .activeDocumentChanged, .paneFocusChanged:
                        if let document = store.activeDocument { try await connection.open(document) }
                    case .documentContentChanged(let id, let revision):
                        if let document = store.document(id: id), document.revision == revision {
                            await connection.change(document)
                        }
                    case .documentClosed(let id):
                        try await connection.close(id)
                    default:
                        break
                    }
                }
                if barrier { try await connection.notify("test/barrier") }
            }

            var messages = server.outgoing.makeAsyncIterator()
            let document = try store.openFile(url: url, inNewTab: true)
            let first = store.paneTree.focusedPaneID
            store.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
            let second = store.paneTree.focusedPaneID
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(store.paneTree.referenceCount(for: document.id), 2)
            try await publish()
            let opened = try await messages.next()
            XCTAssertEqual(opened?.method, "textDocument/didOpen")
            XCTAssertEqual(opened?.params?["textDocument"]?["version"], .integer(0))
            let openBarrier = try await messages.next()
            XCTAssertEqual(openBarrier?.method, "test/barrier")

            for (index, pane) in [first, second].enumerated() {
                store.updatePaneTree { $0.focusPane(pane) }
                try await publish()
                let focusBarrier = try await messages.next()
                XCTAssertEqual(focusBarrier?.method, "test/barrier")

                let content = "package shared\n// pane \(index + 1) 🙂\n"
                store.updateContent(id: document.id, content: content)
                try await publish(barrier: false)
                let change = try await messages.next()
                XCTAssertEqual(change?.method, "textDocument/didChange")
                XCTAssertEqual(change?.params?["textDocument"], .object([
                    "uri": .string(LSPFileURI.encode(url)), "version": .integer(index + 1),
                ]))
                XCTAssertEqual(change?.params?["contentChanges"], .array([.object(["text": .string(content)])]))
                try await connection.notify("test/barrier")
                let editBarrier = try await messages.next()
                XCTAssertEqual(editBarrier?.method, "test/barrier")
            }

            let secondTab = try XCTUnwrap(store.paneTree.pane(id: second)?.activeTabID)
            store.updatePaneTree { $0.closeTab(secondTab, in: second) }
            XCTAssertNotNil(store.document(id: document.id))
            try await publish()
            let firstCloseBarrier = try await messages.next()
            XCTAssertEqual(firstCloseBarrier?.method, "test/barrier")

            let firstTab = try XCTUnwrap(store.paneTree.pane(id: first)?.activeTabID)
            store.updatePaneTree { $0.closeTab(firstTab, in: first) }
            XCTAssertNil(store.document(id: document.id))
            try await publish()
            let closed = try await messages.next()
            XCTAssertEqual(closed?.method, "textDocument/didClose")
            XCTAssertEqual(closed?.params?["textDocument"]?["uri"], .string(LSPFileURI.encode(url)))
            let finalCloseBarrier = try await messages.next()
            XCTAssertEqual(finalCloseBarrier?.method, "test/barrier")
        }
    }

    func testDocumentRequestFlushesStagedChangeBeforeSendingQuery() async throws {
        try await withMockConnection { connection, server in
            var document = goDocument()
            try await connection.open(document)
            var messages = server.outgoing.makeAsyncIterator()
            let opened = try await messages.next()
            XCTAssertEqual(opened?.method, "textDocument/didOpen")
            XCTAssertTrue(document.updateContent("package newer\n"))
            await connection.change(document)

            let snapshot = document
            async let hover: String = connection.request("textDocument/hover", document: snapshot, params: [:])
            let change = try await messages.next()
            XCTAssertEqual(change?.method, "textDocument/didChange")
            XCTAssertEqual(change?.params?["textDocument"]?["version"], .integer(1))
            let pending = try await messages.next()
            let request = try XCTUnwrap(pending)
            XCTAssertEqual(request.method, "textDocument/hover")
            XCTAssertEqual(request.params?["textDocument"]?["uri"], opened?.params?["textDocument"]?["uri"])
            try server.reply(to: request, with: .string("after change"))
            let result = try await hover
            XCTAssertEqual(result, "after change")
        }
    }

    func testDocumentRequestRejectsResponseWhenARevisionIsStaged() async throws {
        try await withMockConnection { connection, server in
            var document = goDocument()
            try await connection.open(document)
            var messages = server.outgoing.makeAsyncIterator()
            _ = try await messages.next()

            let beforeEdit = document
            async let hover: String = connection.request("textDocument/hover", document: beforeEdit, params: [:])
            let pending = try await messages.next()
            let request = try XCTUnwrap(pending)
            XCTAssertEqual(request.method, "textDocument/hover")
            XCTAssertTrue(document.updateContent("package edited\n"))
            await connection.change(document)
            try server.reply(to: request, with: .string("stale hover"))

            do {
                _ = try await hover
                XCTFail("Accepted a hover result for an older document revision")
            } catch LSPConnectionError.staleDocument {
                // Staging a newer revision invalidates the outstanding response immediately.
            }
        }
    }

    private func goDocument() -> Document {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lite-\(UUID()).go")
        return Document(fileURL: url, content: "package original\n")
    }

    private func withMockConnection(
        onEvent: @escaping @Sendable (LSPServerEvent) -> Void = { _ in },
        applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)? = nil,
        _ body: (LSPConnection, MockServer) async throws -> Void
    ) async throws {
        let server = MockServer()
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            server.expire()
        }
        defer { deadline.cancel() }
        let connection = LSPConnection(transport: server, onEvent: onEvent, applyEdit: applyEdit)
        await connection.start()
        do {
            try await body(connection, server)
        } catch {
            await server.finish()
            throw error
        }
        await server.finish()
    }
}

private final class MockServer: JSONRPCTransportProtocol {
    enum Failure: Error { case timedOut, closed }

    struct Message: Decodable, Sendable {
        let id: JSONValue?
        let method: String?
        let params: JSONValue?
        let result: JSONValue?
        let error: JSONValue?

        private enum CodingKeys: CodingKey { case id, method, params, result, error }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decodeIfPresent(JSONValue.self, forKey: .id)
            method = try fields.decodeIfPresent(String.self, forKey: .method)
            params = try fields.decodeIfPresent(JSONValue.self, forKey: .params)
            result = fields.contains(.result) ? try fields.decode(JSONValue.self, forKey: .result) : nil
            error = try fields.decodeIfPresent(JSONValue.self, forKey: .error)
        }
    }

    private let toClient = AsyncThrowingStream<Data, Error>.makeStream()
    private let fromClient = AsyncThrowingStream<Message, Error>.makeStream()

    var incoming: AsyncThrowingStream<Data, Error> { toClient.stream }
    var outgoing: AsyncThrowingStream<Message, Error> { fromClient.stream }

    func send(_ payload: Data) throws {
        let message = try JSONDecoder().decode(Message.self, from: payload)
        if case .terminated = fromClient.continuation.yield(message) {
            throw Failure.closed
        }
    }

    func deliver(_ message: JSONValue) throws {
        let data = try JSONEncoder().encode(message)
        if case .terminated = toClient.continuation.yield(data) {
            throw Failure.closed
        }
    }

    func reply(to request: Message, with result: JSONValue) throws {
        try deliver(.object(["jsonrpc": .string("2.0"), "id": try XCTUnwrap(request.id), "result": result]))
    }

    func notify(_ method: String, params: JSONValue) throws {
        try deliver(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": params]))
    }

    func finish() async {
        toClient.continuation.finish()
        fromClient.continuation.finish()
    }

    func closeOutput() {
        toClient.continuation.finish()
    }

    func expire() {
        toClient.continuation.finish(throwing: Failure.timedOut)
        fromClient.continuation.finish(throwing: Failure.timedOut)
    }
}
