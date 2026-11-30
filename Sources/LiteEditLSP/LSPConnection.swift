import Foundation
import LiteEditCore

package enum LSPServerEvent: Sendable {
    case starting
    case ready
    case unavailable(String)
    case diagnostics(LSPPublishDiagnosticsParams)
    case logMessage(String)
    case progress(JSONValue)
    case disconnected
}

package enum LSPConnectionError: LocalizedError {
    case invalidFrame
    case disconnected(String?)
    case timedOut(String)
    case invalidPosition
    case executableNotFound
    case unsupportedDocument
    case staleDocument
    case unsupportedCapability
    case positionEncoding(String)
    case response(code: Int, message: String)

    package var errorDescription: String? {
        switch self {
        case .invalidFrame: return "The language server sent an invalid JSON-RPC frame."
        case .disconnected(let detail):
            let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return detail.isEmpty ? "The language server disconnected." : detail
        case .timedOut(let method): return "The language server timed out waiting for \(method)."
        case .invalidPosition: return "The language server position is outside a valid line range."
        case .executableNotFound: return "The language server executable is unavailable. Set its path in Settings."
        case .unsupportedDocument: return "Choose a saved document with a configured language server."
        case .staleDocument: return "The document changed while the request was running."
        case .unsupportedCapability: return "This language server does not support the requested operation."
        case .positionEncoding(let value): return "The language server selected unsupported position encoding \(value)."
        case .response(_, let message): return message
        }
    }
}

actor LSPConnection {
    private struct Envelope: Decodable {
        struct ServerError: Decodable {
            let code: Int
            let message: String
        }

        let jsonrpc: String
        let id: JSONValue?
        let method: String?
        let error: ServerError?
    }

    private struct Response<Value: Decodable>: Decodable {
        let result: Value
    }

    private struct MethodParams<Value: Decodable>: Decodable {
        let params: Value
    }

    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
    }

    private let transport: any JSONRPCTransportProtocol
    private let onEvent: @Sendable (LSPServerEvent) -> Void
    private let applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)?
    private let configuration: JSONValue
    private let configurationSection: String?
    private let workspaceFolders: JSONValue
    private var readTask: Task<Void, Never>?
    private var pending: [Int: Pending] = [:]
    private var nextID = 0
    private var failure: Error?
    private var stopping = false
    private var shutdownTask: Task<Void, Never>?
    private var transportFinish: Task<Void, Never>?
    private var documents = LSPDocumentSync()
    private var changes: [DocumentID: Task<Void, Never>] = [:]

    init(transport: any JSONRPCTransportProtocol,
         onEvent: @escaping @Sendable (LSPServerEvent) -> Void = { _ in },
         applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)? = nil,
         configuration: JSONValue = .object([:]), workspaceFolders: JSONValue = .array([]),
         configurationSection: String? = "gopls") {
        self.transport = transport
        self.onEvent = onEvent
        self.applyEdit = applyEdit
        self.configuration = configuration
        self.configurationSection = configurationSection
        self.workspaceFolders = workspaceFolders
    }

    func start() {
        guard readTask == nil, failure == nil, !stopping else { return }
        let incoming = transport.incoming
        readTask = Task { [weak self] in
            do {
                for try await payload in incoming {
                    await self?.receive(payload)
                }
                await self?.disconnected(LSPConnectionError.disconnected(nil))
            } catch {
                await self?.disconnected(error)
            }
        }
    }

    func request<T: Decodable & Sendable>(
        _ method: String, params: JSONValue? = nil, uri: String? = nil
    ) async throws -> T {
        guard !stopping else { throw LSPConnectionError.disconnected(nil) }
        let translate = documents.encoding == .utf8 && method != "workspace/executeCommand"
        let params = try translate ? params.map { try convert($0, uri: uri, direction: .toWire) } : params
        let payload = try await requestPayload(method, params: params, timeout: .seconds(method == "initialize" ? 15 : 45))
        if translate, method != "textDocument/semanticTokens/full" {
            try Task.checkCancellation()
            let response = try JSONDecoder().decode(Response<JSONValue>.self, from: payload)
            return try convert(response.result, uri: uri, direction: .fromWire).decode(T.self)
        }
        return try await Self.decodeResponse(payload, as: T.self)
    }

    private nonisolated static func decodeResponse<T: Decodable & Sendable>(_ payload: Data, as type: T.Type) async throws -> T {
        try Task.checkCancellation()
        return try JSONDecoder().decode(Response<T>.self, from: payload).result
    }

    func notify(_ method: String, params: JSONValue? = nil) throws {
        guard !stopping else { throw LSPConnectionError.disconnected(nil) }
        try sendNotification(method, params: params)
    }

    var isConnected: Bool { failure == nil && !stopping }

    func configureSync(incremental: Bool, includeTextOnSave: Bool) {
        documents.incremental = incremental
        documents.includeTextOnSave = includeTextOnSave
    }

    func configure(_ capabilities: LSPServerCapabilities) {
        documents.options = capabilities.sync
        documents.encoding = capabilities.positionEncoding
    }

    private func convert(_ value: JSONValue, uri: String?, direction: LSPUTF8Coordinates.Direction) throws -> JSONValue {
        let snapshot = documents
        var converter = LSPCoordinatePayload(direction: direction, openText: snapshot.text)
        return try converter.convert(value, uri: uri)
    }

    func open(_ document: Document) throws {
        _ = try documents.synchronize(document, notify: notify)
    }

    func change(_ document: Document) {
        guard isConnected, documents.stage(document) else { return }
        let id = document.id
        changes[id]?.cancel()
        changes[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(175))
                try Task.checkCancellation()
                try await self?.flush(id)
            } catch is CancellationError {
                return
            } catch {
                await self?.disconnected(error)
            }
        }
    }

    private func flush(_ id: DocumentID) throws {
        try Task.checkCancellation()
        changes[id] = nil
        try documents.flush(id, notify: notify)
    }

    func save(_ document: Document) throws {
        try documents.save(document, notify: notify)
    }

    func close(_ id: DocumentID) throws {
        changes.removeValue(forKey: id)?.cancel()
        try documents.close(id, notify: notify)
    }

    func request<T: Decodable & Sendable>(
        _ method: String, document: Document, params: [String: JSONValue]
    ) async throws -> T {
        try Task.checkCancellation()
        let uri = try documents.synchronize(document, notify: notify)
        var fields = params
        fields["textDocument"] = .object(["uri": .string(uri)])
        let result: T = try await request(method, params: .object(fields), uri: uri)
        guard documents.matches(document, uri: uri) else { throw LSPConnectionError.staleDocument }
        return result
    }

    func request<T: Decodable & Sendable>(
        _ method: String, document: Document, offset: Int, params: [String: JSONValue] = [:]
    ) async throws -> T {
        let map = TextCoordinateMap(lspText: document.content)
        guard let coordinate = map.exactPosition(atUTF16Offset: offset) else { throw LSPConnectionError.invalidPosition }
        var fields = params
        fields["position"] = try .from(LSPPosition(coordinate))
        return try await request(method, document: document, params: fields)
    }

    private func requestPayload(
        _ method: String, params: JSONValue?, timeout: Duration
    ) async throws -> Data {
        if let failure { throw failure }
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    await self?.cancel(id, with: LSPConnectionError.timedOut(method))
                }
                pending[id] = Pending(continuation: continuation, timeout: timer)
                var fields: [String: JSONValue] = ["id": .integer(id), "method": .string(method)]
                fields["params"] = params
                do { try send(fields) }
                catch { complete(id, with: .failure(error)) }
            }
        } onCancel: {
            Task { await self.cancel(id, with: CancellationError()) }
        }
    }

    private func sendNotification(_ method: String, params: JSONValue? = nil) throws {
        var fields: [String: JSONValue] = ["method": .string(method)]
        fields["params"] = params
        try send(fields)
    }

    private func send(_ fields: [String: JSONValue]) throws {
        if let failure { throw failure }
        var message = fields
        message["jsonrpc"] = .string("2.0")
        try transport.send(JSONEncoder().encode(message))
    }

    private func complete(_ id: Int, with result: Result<Data, Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }

    private func cancel(_ id: Int, with error: Error) {
        guard pending[id] != nil else { return }
        try? sendNotification("$/cancelRequest", params: .object(["id": .integer(id)]))
        complete(id, with: .failure(error))
    }

    private func receive(_ payload: Data) {
        let decoder = JSONDecoder()
        guard let message = try? decoder.decode(Envelope.self, from: payload),
              message.jsonrpc == "2.0" else { return }
        if let method = message.method {
            if method == "textDocument/publishDiagnostics", message.id == nil {
                if documents.encoding == .utf8,
                   let raw = try? decoder.decode(MethodParams<JSONValue>.self, from: payload).params,
                   let translated = try? convert(raw, uri: nil, direction: .fromWire),
                   let diagnostics = try? translated.decode(LSPPublishDiagnosticsParams.self) {
                    onEvent(.diagnostics(diagnostics))
                } else if documents.encoding == .utf16,
                          let diagnostic = try? decoder.decode(MethodParams<LSPPublishDiagnosticsParams>.self, from: payload) {
                    onEvent(.diagnostics(diagnostic.params))
                }
                return
            }
            let params = try? decoder.decode(MethodParams<JSONValue>.self, from: payload).params
            if let id = message.id {
                handleRequest(method, id: id, params: params)
            } else {
                handleNotification(method, params: params)
            }
        } else if case .integer(let id) = message.id {
            if let error = message.error {
                complete(id, with: .failure(LSPConnectionError.response(code: error.code, message: error.message)))
            } else {
                // Hand the original bytes to the waiting request. Large token
                // arrays never pass through JSONValue or a second encode.
                complete(id, with: .success(payload))
            }
        }
    }

    private func handleNotification(_ method: String, params: JSONValue?) {
        switch method {
        case "window/logMessage", "window/showMessage":
            if let message = params?["message"]?.string { onEvent(.logMessage(message)) }
        case "$/progress":
            if let params { onEvent(.progress(params)) }
        default: break
        }
    }

    private func handleRequest(_ method: String, id: JSONValue, params: JSONValue?) {
        switch method {
        case "window/workDoneProgress/create", "client/registerCapability",
             "client/unregisterCapability", "window/showMessageRequest":
            reply(id, result: .null)
        case "workspace/configuration":
            let items = params?["items"]?.array ?? []
            reply(id, result: .array(items.map { settings(for: $0["section"]?.string) }))
        case "workspace/workspaceFolders":
            reply(id, result: workspaceFolders)
        case "workspace/applyEdit":
            guard let rawEdit = params?["edit"], let applyEdit, !stopping else {
                reply(id, result: .object(["applied": .bool(false)]))
                return
            }
            let edit: LSPWorkspaceEdit
            do {
                let normalized = documents.encoding == .utf8
                    ? try convert(rawEdit, uri: nil, direction: .fromWire) : rawEdit
                edit = try normalized.decode(LSPWorkspaceEdit.self)
            } catch {
                reply(id, result: .object(["applied": .bool(false)]))
                return
            }
            Task { [weak self] in
                let result = await applyEdit(edit)
                await self?.reply(id, result: (try? JSONValue.from(result)) ?? .object(["applied": .bool(false)]))
            }
        default:
            try? send(["id": id, "error": .object(["code": .integer(-32601),
                                                  "message": .string("Unsupported request: \(method)")])])
        }
    }

    private func settings(for section: String?) -> JSONValue {
        guard let configurationSection else { return .null }
        guard let section, !section.isEmpty else { return .object([configurationSection: configuration]) }
        let parts = section.split(separator: ".")
        guard let first = parts.first, first == configurationSection else { return .null }
        return parts.dropFirst().reduce(configuration) { $0[String($1)] ?? .null }
    }

    private func reply(_ id: JSONValue, result: JSONValue) {
        try? send(["id": id, "result": result])
    }

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        stopping = true
        let task = Task { await performShutdown() }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        for change in changes.values { change.cancel() }
        changes.removeAll()
        for id in Array(pending.keys) { cancel(id, with: CancellationError()) }
        if failure == nil {
            _ = try? await requestPayload("shutdown", params: nil, timeout: .seconds(1))
            try? sendNotification("exit")
        }
        await finishTransport().value
        disconnected(LSPConnectionError.disconnected(nil))
        readTask?.cancel()
        readTask = nil
    }

    private func disconnected(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        for change in changes.values { change.cancel() }
        changes.removeAll()
        for id in Array(pending.keys) { complete(id, with: .failure(error)) }
        if !stopping {
            _ = finishTransport()
            onEvent(.disconnected)
        }
    }

    private func finishTransport() -> Task<Void, Never> {
        if let transportFinish { return transportFinish }
        let transport = self.transport
        let task = Task { await transport.finish() }
        transportFinish = task
        return task
    }
}
