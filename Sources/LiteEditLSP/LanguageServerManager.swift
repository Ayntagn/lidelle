import Foundation
import LiteEditCore
import LiteEditSyntax

package actor LanguageServerManager {
    private struct Session {
        let root: URL
        let executable: URL
        let connection: LSPConnection
        let legend: LSPSemanticTokensLegend?
    }

    private struct Startup {
        let id = UUID()
        let root: URL
        let executable: URL?
        let task: Task<Session, Error>
    }

    private struct Shutdown {
        let id = UUID()
        let task: Task<Void, Never>
    }

    private let environment: [String: String]
    private let onEvent: @Sendable (LSPServerEvent) -> Void
    private let applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)?
    private var session: Session?
    private var startup: Startup?
    private var stopping: Shutdown?

    package init(environment: [String: String] = ProcessInfo.processInfo.environment,
                 onEvent: @escaping @Sendable (LSPServerEvent) -> Void = { _ in },
                 applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)? = nil) {
        self.environment = environment
        self.onEvent = onEvent
        self.applyEdit = applyEdit
    }

    package static func discover() async -> URL? {
        let path = await MainActor.run { UserDefaults.standard.string(forKey: ModuleSettingsStore.goplsPathKey) }
        return await discover(configuredPath: path)
    }

    package static func discover(configuredPath: String?) async -> URL? {
        await GoServerDiscovery.executable(configuredPath: configuredPath, environment: ProcessInfo.processInfo.environment)
    }

    package static func supports(_ document: Document) -> Bool {
        LSPDocumentSync.languageID(for: document) != nil
    }

    package static func workspaceRoot(for file: URL?, workspace: URL? = nil) -> URL? {
        if let file, file.pathExtension.lowercased() == "go" || ["go.mod", "go.work"].contains(file.lastPathComponent) {
            let enclosing = LSPFileURI.canonicalURL(file).deletingLastPathComponent()
            return findRoot(from: enclosing) ?? enclosing
        }
        if let workspace { return findRoot(from: LSPFileURI.canonicalURL(workspace)) }
        return nil
    }

    private static func findRoot(from directory: URL) -> URL? {
        var cursor = directory
        var module: URL?
        while true {
            if isFile(cursor.appendingPathComponent("go.work")) { return cursor }
            if module == nil, isFile(cursor.appendingPathComponent("go.mod")) { module = cursor }
            if cursor.path == "/" { return module }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { return module }
            cursor = parent
        }
    }

    private static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    package func start(root: URL, executable: URL? = nil) async throws {
        let root = LSPFileURI.canonicalURL(root)
        while true {
            try Task.checkCancellation()
            if let stopping {
                await finish(stopping)
            } else if let startup {
                if startup.root == root, startup.executable == executable { return try await finish(startup) }
                await shutdown()
            } else if let session {
                if session.root == root,
                   executable.map(LSPFileURI.canonicalURL).map({ $0 == session.executable }) ?? true {
                    let connected = await session.connection.isConnected
                    guard self.session?.connection === session.connection else { continue }
                    if connected { return }
                }
                await shutdown()
            } else {
                break
            }
        }
        let environment = self.environment
        let onEvent = self.onEvent
        let applyEdit = self.applyEdit
        let launch = Startup(root: root, executable: executable, task: Task {
            try await Self.launch(root: root, executable: executable, environment: environment,
                                  onEvent: onEvent, applyEdit: applyEdit)
        })
        startup = launch
        try await finish(launch)
    }

    private func finish(_ launch: Startup) async throws {
        do {
            let result = try await launch.task.value
            if startup?.id == launch.id {
                session = result
                startup = nil
            } else if session?.connection !== result.connection {
                throw CancellationError()
            }
            try Task.checkCancellation()
        } catch {
            if startup?.id == launch.id { startup = nil }
            throw error
        }
    }

    private static func launch(
        root: URL, executable: URL?, environment: [String: String],
        onEvent: @escaping @Sendable (LSPServerEvent) -> Void,
        applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)?
    ) async throws -> Session {
        let server: URL
        if let executable {
            server = executable
        } else {
            let path = await MainActor.run { UserDefaults.standard.string(forKey: ModuleSettingsStore.goplsPathKey) }
            guard let discovered = await GoServerDiscovery.executable(configuredPath: path, environment: environment) else {
                throw LSPConnectionError.executableNotFound
            }
            server = discovered
        }
        let launchEnvironment = await GoServerDiscovery.launchEnvironment(environment, executable: server)
        try Task.checkCancellation()
        let uri = LSPFileURI.encode(root)
        let workspaceFolders: JSONValue = .array([.object(["uri": .string(uri), "name": .string(root.lastPathComponent)])])
        let transport = try JSONRPCTransport(executable: server, directory: root,
                                             environment: launchEnvironment)
        let connection = LSPConnection(transport: transport, onEvent: onEvent, applyEdit: applyEdit,
                                       configuration: configuration, workspaceFolders: workspaceFolders)
        await connection.start()
        do {
            let result: InitializeResult = try await connection.request("initialize", params: .object([
                "processId": .integer(Int(ProcessInfo.processInfo.processIdentifier)),
                "clientInfo": .object(["name": .string("LiteEdit")]),
                "rootUri": .string(uri),
                "workspaceFolders": workspaceFolders,
                "capabilities": capabilities,
                "initializationOptions": configuration,
            ]))
            if let encoding = result.capabilities["positionEncoding"]?.string, encoding != "utf-16" {
                throw LSPConnectionError.positionEncoding(encoding)
            }
            let sync = result.capabilities["textDocumentSync"]
            await connection.configureSync(incremental: sync == .integer(2) || sync?["change"] == .integer(2),
                                           includeTextOnSave: sync?["save"]?["includeText"] == .bool(true))
            try await connection.notify("initialized", params: .object([:]))
            try Task.checkCancellation()
            return Session(root: root, executable: LSPFileURI.canonicalURL(server), connection: connection,
                           legend: try result.capabilities["semanticTokensProvider"]?["legend"]?.decode(LSPSemanticTokensLegend.self))
        } catch {
            await connection.shutdown()
            throw error
        }
    }

    package func shutdown() async {
        if let stopping {
            await finish(stopping)
            return
        }
        let previous = session
        let launching = startup
        session = nil
        startup = nil
        launching?.task.cancel()
        let stop = Shutdown(task: Task {
            if let previous { await previous.connection.shutdown() }
            if let launched = try? await launching?.task.value { await launched.connection.shutdown() }
        })
        stopping = stop
        await finish(stop)
    }

    private func finish(_ work: Shutdown) async {
        await work.task.value
        if stopping?.id == work.id { stopping = nil }
    }

    private func connection() throws -> LSPConnection {
        guard let session else { throw LSPConnectionError.disconnected(nil) }
        return session.connection
    }

    package func open(_ document: Document) async throws { try await connection().open(document) }
    package func change(_ document: Document) async { await session?.connection.change(document) }
    package func save(_ document: Document) async throws { try await connection().save(document) }
    package func close(_ id: DocumentID) async throws { try await connection().close(id) }

    package func didChangeFiles(_ urls: [URL]) async throws {
        let uris = Set(urls.map(LSPFileURI.encode)).sorted()
        guard !uris.isEmpty else { return }
        try await connection().notify("workspace/didChangeWatchedFiles", params: .object([
            "changes": .array(uris.map { .object(["uri": .string($0), "type": .integer(2)]) }),
        ]))
    }

    package func definition(document: Document, offset: Int) async throws -> [LSPLocation] {
        let result: DefinitionResult? = try await at("textDocument/definition", document: document, offset: offset)
        return result?.locations ?? []
    }

    package func references(
        document: Document, offset: Int, includeDeclaration: Bool
    ) async throws -> [LSPLocation] {
        try await at("textDocument/references", document: document, offset: offset, params: [
            "context": .object(["includeDeclaration": .bool(includeDeclaration)]),
        ]) ?? []
    }

    package func hover(document: Document, offset: Int) async throws -> LSPHover? {
        try await at("textDocument/hover", document: document, offset: offset)
    }

    package func prepareCallHierarchy(document: Document, offset: Int) async throws -> [LSPCallHierarchyItem] {
        try await connection().prepareCallHierarchy(document: document, offset: offset)
    }

    package func incomingCalls(item: LSPCallHierarchyItem) async throws -> [LSPCallHierarchyIncomingCall] {
        try await connection().incomingCalls(item: item)
    }

    package func outgoingCalls(item: LSPCallHierarchyItem) async throws -> [LSPCallHierarchyOutgoingCall] {
        try await connection().outgoingCalls(item: item)
    }

    package func prepareTypeHierarchy(document: Document, offset: Int) async throws -> [LSPTypeHierarchyItem] {
        try await connection().prepareTypeHierarchy(document: document, offset: offset)
    }

    package func supertypes(item: LSPTypeHierarchyItem) async throws -> [LSPTypeHierarchyItem] {
        try await connection().supertypes(item: item)
    }

    package func subtypes(item: LSPTypeHierarchyItem) async throws -> [LSPTypeHierarchyItem] {
        try await connection().subtypes(item: item)
    }

    package func documentSymbols(document: Document) async throws -> [LSPDocumentSymbol] {
        let result: DocumentSymbolResult? = try await connection().request("textDocument/documentSymbol", document: document, params: [:])
        return result?.symbols ?? []
    }

    package func workspaceSymbols(query: String) async throws -> [LSPSymbolInformation] {
        let result: [LSPSymbolInformation]? = try await connection().request("workspace/symbol", params: .object(["query": .string(query)]))
        return result ?? []
    }

    package func rename(document: Document, offset: Int, newName: String) async throws -> LSPWorkspaceEdit? {
        try await at("textDocument/rename", document: document, offset: offset, params: ["newName": .string(newName)])
    }

    package func format(document: Document) async throws -> [LSPTextEdit] {
        let config = document.editorConfig
        let tabSize = config?.indentSize ?? config?.tabWidth ?? 4
        let result: [LSPTextEdit]? = try await connection().request("textDocument/formatting", document: document, params: [
            "options": .object(["tabSize": .integer(tabSize), "insertSpaces": .bool(config?.indentStyle == .space)]),
        ])
        return result ?? []
    }

    package func formatIfAvailable(document: Document) async throws -> [LSPTextEdit]? {
        do { return try await format(document: document) }
        catch LSPConnectionError.disconnected { return nil }
        catch LSPConnectionError.response(-32601, _) { return nil }
    }

    package func codeActions(document: Document, range: LSPRange, diagnostics: [LSPDiagnostic]) async throws -> [LSPCodeAction] {
        let result: [LSPCodeAction]? = try await connection().request("textDocument/codeAction", document: document, params: [
            "range": try .from(range),
            "context": .object(["diagnostics": try .from(diagnostics)]),
        ])
        return result ?? []
    }

    package func resolve(_ action: LSPCodeAction) async throws -> LSPCodeAction {
        guard action.data != nil else { return action }
        return try await connection().request("codeAction/resolve", params: .from(action))
    }

    package func execute(_ command: LSPCommand) async throws {
        var params: [String: JSONValue] = ["command": .string(command.command)]
        if let arguments = command.arguments { params["arguments"] = .array(arguments) }
        let _: JSONValue = try await connection().request("workspace/executeCommand", params: .object(params))
    }

    package func inlayHints(document: Document, range: LSPRange) async throws -> [LSPInlayHint] {
        let result: [LSPInlayHint]? = try await connection().request("textDocument/inlayHint", document: document, params: [
            "range": try .from(range),
        ])
        return result ?? []
    }

    package func semanticTokens(document: Document) async throws -> [SemanticTokenSpan] {
        guard let session, let legend = session.legend else { return [] }
        let result: LSPSemanticTokens? = try await session.connection.request(
            "textDocument/semanticTokens/full", document: document, params: [:]
        )
        return try result?.spans(in: document.content, legend: legend) ?? []
    }

    private func at<T: Decodable & Sendable>(
        _ method: String, document: Document, offset: Int, params: [String: JSONValue] = [:]
    ) async throws -> T {
        try await connection().request(method, document: document, offset: offset, params: params)
    }

    private struct InitializeResult: Decodable, Sendable {
        let capabilities: JSONValue
    }

    private static let configuration: JSONValue = .object([
        "semanticTokens": .bool(true),
        "hints": .object([
            "assignVariableTypes": .bool(true),
            "compositeLiteralFields": .bool(true),
            "constantValues": .bool(true),
            "parameterNames": .bool(true),
            "rangeVariableTypes": .bool(true),
        ]),
    ])

    private static let capabilities: JSONValue = .object([
        "general": .object(["positionEncodings": .array([.string("utf-16")])]),
        "window": .object(["workDoneProgress": .bool(true)]),
        "workspace": .object([
            "workspaceFolders": .bool(true), "configuration": .bool(true), "applyEdit": .bool(true),
            "workspaceEdit": .object(["documentChanges": .bool(true), "failureHandling": .string("transactional")]),
        ]),
        "textDocument": .object([
            "callHierarchy": .object(["dynamicRegistration": .bool(false)]),
            "typeHierarchy": .object(["dynamicRegistration": .bool(false)]),
            "definition": .object(["linkSupport": .bool(true)]),
            "documentSymbol": .object(["hierarchicalDocumentSymbolSupport": .bool(true)]),
            "hover": .object(["contentFormat": .array([.string("plaintext"), .string("markdown")])]),
            "publishDiagnostics": .object(["versionSupport": .bool(true), "dataSupport": .bool(true)]),
            "semanticTokens": .object([
                "requests": .object(["full": .bool(true)]),
                "formats": .array([.string("relative")]),
                "tokenTypes": .array([
                    "namespace", "type", "class", "enum", "struct", "interface", "typeParameter", "parameter",
                    "variable", "property", "enumMember", "function", "method", "macro", "keyword", "modifier",
                    "comment", "string", "number", "regexp", "operator", "decorator",
                ].map(JSONValue.string)),
                "tokenModifiers": .array([
                    "declaration", "definition", "readonly", "static", "deprecated", "abstract", "async",
                    "modification", "documentation", "defaultLibrary",
                ].map(JSONValue.string)),
            ]),
            "codeAction": .object([
                "dataSupport": .bool(true), "disabledSupport": .bool(true),
                "codeActionLiteralSupport": .object(["codeActionKind": .object([
                    "valueSet": .array(["", "quickfix", "refactor", "refactor.extract", "refactor.inline",
                                        "refactor.rewrite", "source", "source.organizeImports", "source.fixAll"]
                        .map(JSONValue.string)),
                ])]),
                "resolveSupport": .object(["properties": .array([.string("edit")])]),
            ]),
        ]),
    ])
}

private struct DefinitionResult: Decodable, Sendable {
    let locations: [LSPLocation]

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let location = try? value.decode(LSPLocation.self) { locations = [location] }
        else if let entries = try? value.decode([LSPLocation].self) { locations = entries }
        else { locations = try value.decode([LSPLocationLink].self).map(\.location) }
    }
}

private struct DocumentSymbolResult: Decodable, Sendable {
    let symbols: [LSPDocumentSymbol]

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let entries = try? value.decode([LSPDocumentSymbol].self) {
            symbols = entries
        } else {
            symbols = try value.decode([LSPSymbolInformation].self).map {
                LSPDocumentSymbol(name: $0.name, detail: $0.containerName, kind: $0.kind,
                                  range: $0.location.range, selectionRange: $0.location.range, children: nil)
            }
        }
    }
}
