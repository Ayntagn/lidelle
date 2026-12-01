import Foundation
import LiteEditCore
import LiteEditSyntax

package actor LanguageServerManager {
    private struct Session {
        let id: UUID
        let launch: LanguageServerLaunch
        let connection: LSPConnection
        let capabilities: LSPServerCapabilities
    }

    private struct Startup {
        let id: UUID
        let launch: LanguageServerLaunch
        let task: Task<Session, Error>
    }

    private struct Shutdown {
        let id = UUID()
        let task: Task<Void, Never>
    }

    private struct PendingOpen {
        let id = UUID()
        let key: LanguageServerSessionKey
        var document: Document
    }

    private struct Route {
        let key: LanguageServerSessionKey
        let url: URL?
        let languageID: String?

        init(key: LanguageServerSessionKey, document: Document) {
            self.key = key
            url = document.fileURL
            languageID = LSPDocumentSync.languageID(for: document)
        }

        func matches(_ document: Document) -> Bool {
            url == document.fileURL && languageID == LSPDocumentSync.languageID(for: document)
        }
    }

    private let environment: [String: String]
    private let onEvent: @Sendable (LSPServerEvent) -> Void
    private let onSessionEvent: @Sendable (LanguageServerSessionKey, UUID, LSPServerEvent) -> Void
    private let applyEdit: (@Sendable (LanguageServerSessionKey, UUID, LSPWorkspaceEdit) async -> LSPApplyEditResult)?
    private var sessions: [LanguageServerSessionKey: Session] = [:]
    private var startups: [LanguageServerSessionKey: Startup] = [:]
    private var managedStartupIDs: [LanguageServerSessionKey: UUID] = [:]
    private var stops: [LanguageServerSessionKey: Shutdown] = [:]
    private var pendingOpens: [DocumentID: PendingOpen] = [:]
    private var routes: [DocumentID: Route] = [:]
    private var legacyGoKey: LanguageServerSessionKey?
    private var shutdownWork: Shutdown?

    package init(environment: [String: String] = ProcessInfo.processInfo.environment,
                 onEvent: @escaping @Sendable (LSPServerEvent) -> Void = { _ in },
                 applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)? = nil,
                 onSessionEvent: @escaping @Sendable (LanguageServerSessionKey, UUID, LSPServerEvent) -> Void = { _, _, _ in },
                 applySessionEdit: (@Sendable (LanguageServerSessionKey, UUID, LSPWorkspaceEdit) async -> LSPApplyEditResult)? = nil) {
        self.environment = environment
        self.onEvent = onEvent
        self.onSessionEvent = onSessionEvent
        if let applySessionEdit {
            self.applyEdit = applySessionEdit
        } else if let applyEdit {
            self.applyEdit = { _, _, edit in await applyEdit(edit) }
        } else {
            self.applyEdit = nil
        }
    }

    package static func discover() async -> URL? {
        let path = await MainActor.run { UserDefaults.standard.string(forKey: ModuleSettingsStore.goplsPathKey) }
        return await discover(configuredPath: path)
    }

    package static func discover(configuredPath: String?) async -> URL? {
        await GoServerDiscovery.executable(configuredPath: configuredPath, environment: ProcessInfo.processInfo.environment)
    }

    package static func supports(_ document: Document, configuration: LanguageServerConfiguration? = nil) -> Bool {
        guard configuration?.enabled != false, LSPDocumentSync.languageID(for: document) != nil else { return false }
        return LanguageServerPreset.defaultPreset(for: effectiveLanguage(for: document)) != nil ||
            configuration?.executablePath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    package static func effectiveLanguage(for document: Document) -> DocumentLanguage {
        LSPDocumentSync.documentLanguage(for: document)
    }

    package static func sessionKey(
        for document: Document, workspace: URL? = nil, configuration: LanguageServerConfiguration? = nil
    ) -> LanguageServerSessionKey? {
        LanguageServerLaunch(document: document, workspace: workspace, configuration: configuration)?.key
    }

    package static func workspaceRoot(for file: URL?, workspace: URL? = nil) -> URL? {
        if let file { return sessionKey(for: Document(fileURL: file), workspace: workspace)?.root }
        return workspace.flatMap { LanguageServerPreset.gopls.projectRoot(from: $0) }
    }

    // Keep the explicit Go entry point for callers that start an integration
    // fixture themselves. Interactive clients use open(_:workspace:configuration:).
    package func start(root: URL, executable: URL? = nil) async throws {
        let path: String?
        if let executable { path = executable.path }
        else { path = await MainActor.run { UserDefaults.standard.string(forKey: ModuleSettingsStore.goplsPathKey) } }
        let key = LanguageServerSessionKey(root: root, serverID: LanguageServerPreset.gopls.rawValue)
        let launch = LanguageServerLaunch(key: key, preset: .gopls, executablePath: path, arguments: [], workspace: nil)
        _ = try await ensure(launch)
        legacyGoKey = key
    }

    package var sessionKeys: Set<LanguageServerSessionKey> { Set(sessions.keys) }

    private func ensure(_ launch: LanguageServerLaunch, opening: PendingOpen? = nil,
                        sessionID: UUID? = nil) async throws -> Session {
        let key = launch.key
        while true {
            try Task.checkCancellation()
            guard shutdownWork == nil else { throw CancellationError() }
            if let opening, pendingOpens[opening.document.id]?.id != opening.id { throw CancellationError() }
            if let stopping = stops[key] {
                await finish(stopping, for: key)
            } else if let startup = startups[key] {
                if (sessionID == nil || startup.id == sessionID), startup.launch.sameServer(as: launch) {
                    return try await finish(startup)
                }
                await stopSession(key)
            } else if let current = sessions[key] {
                let connected = await current.connection.isConnected
                guard sessions[key]?.id == current.id else { continue }
                if (sessionID == nil || current.id == sessionID), current.launch.sameServer(as: launch) {
                    if connected { return current }
                    if sessionID != nil { throw LSPConnectionError.disconnected(nil) }
                }
                await stopSession(key)
            } else {
                break
            }
        }

        let id = sessionID ?? UUID()
        // One managed generation can launch only one process. Its owner must
        // issue a new generation after a failure or disconnect.
        if managedStartupIDs[key] == id { throw LSPConnectionError.disconnected(nil) }
        managedStartupIDs[key] = sessionID
        let environment = self.environment
        let onEvent = self.onEvent
        let onSessionEvent = self.onSessionEvent
        let applyEdit = self.applyEdit
        let callback: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)?
        if let applyEdit { callback = { edit in await applyEdit(key, id, edit) } }
        else { callback = nil }
        let startup = Startup(id: id, launch: launch, task: Task {
            try await Self.launch(launch, id: id, environment: environment, onEvent: { event in
                onEvent(event)
                onSessionEvent(key, id, event)
            }, applyEdit: callback)
        })
        startups[key] = startup
        onSessionEvent(key, id, .starting)
        return try await finish(startup)
    }

    private func finish(_ startup: Startup) async throws -> Session {
        let key = startup.launch.key
        do {
            let session = try await startup.task.value
            guard await session.connection.isConnected else { throw LSPConnectionError.disconnected(nil) }
            if startups[key]?.id == startup.id {
                sessions[key] = session
                startups[key] = nil
                onSessionEvent(key, session.id, .ready)
            } else if sessions[key]?.id != session.id {
                throw CancellationError()
            }
            try Task.checkCancellation()
            return session
        } catch {
            if startups[key]?.id == startup.id {
                startups[key] = nil
                if !(error is CancellationError) { onSessionEvent(key, startup.id, .unavailable(error.localizedDescription)) }
            }
            throw error
        }
    }

    private static func launch(
        _ launch: LanguageServerLaunch, id: UUID, environment: [String: String],
        onEvent: @escaping @Sendable (LSPServerEvent) -> Void,
        applyEdit: (@Sendable (LSPWorkspaceEdit) async -> LSPApplyEditResult)?
    ) async throws -> Session {
        let root = launch.key.root
        let excludedRoots = [root] + [launch.workspace].compactMap { $0 }
        guard let server = await LanguageServerDiscovery.executable(
            preset: launch.preset, configuredPath: launch.executablePath, environment: environment,
            excludedRoots: excludedRoots
        ) else { throw LSPConnectionError.executableNotFound }
        let launchEnvironment = LanguageServerDiscovery.launchEnvironment(
            environment, executable: server, excludedRoots: excludedRoots
        )
        try Task.checkCancellation()
        let uri = LSPFileURI.encode(root)
        let workspaceFolders: JSONValue = .array([.object(["uri": .string(uri), "name": .string(root.lastPathComponent)])])
        let transport = try JSONRPCTransport(executable: server, arguments: launch.arguments, directory: root,
                                             environment: launchEnvironment, onLog: { onEvent(.logMessage($0)) })
        let configuration: JSONValue = launch.preset == .gopls ? goConfiguration : .object([:])
        let connection = LSPConnection(transport: transport, onEvent: onEvent, applyEdit: applyEdit,
                                       configuration: configuration, workspaceFolders: workspaceFolders,
                                       configurationSection: launch.preset == .gopls ? "gopls" : nil)
        await connection.start()
        do {
            let result: InitializeResult = try await connection.request("initialize", params: .object([
                "processId": .integer(Int(ProcessInfo.processInfo.processIdentifier)),
                "clientInfo": .object(["name": .string("LiteEdit")]),
                "rootPath": .string(root.path),
                "rootUri": .string(uri),
                "workspaceFolders": workspaceFolders,
                "capabilities": clientCapabilities,
                "initializationOptions": configuration,
            ]))
            let capabilities = try LSPServerCapabilities(result.capabilities)
            await connection.configure(capabilities)
            try await connection.notify("initialized", params: .object([:]))
            try Task.checkCancellation()
            return Session(id: id, launch: launch, connection: connection, capabilities: capabilities)
        } catch {
            await connection.shutdown()
            throw error
        }
    }

    package func stop(_ key: LanguageServerSessionKey) async {
        pendingOpens = pendingOpens.filter { $0.value.key != key }
        managedStartupIDs[key] = nil
        if legacyGoKey == key { legacyGoKey = nil }
        await stopSession(key)
    }

    private func stopSession(_ key: LanguageServerSessionKey) async {
        if let stopping = stops[key] {
            await finish(stopping, for: key)
            return
        }
        let previous = sessions.removeValue(forKey: key)
        let launching = startups.removeValue(forKey: key)
        routes = routes.filter { $0.value.key != key }
        guard previous != nil || launching != nil else { return }
        launching?.task.cancel()
        let work = Shutdown(task: Task {
            if let previous { await previous.connection.shutdown() }
            if let launched = try? await launching?.task.value { await launched.connection.shutdown() }
        })
        stops[key] = work
        await finish(work, for: key)
    }

    package func shutdown() async {
        if let shutdownWork {
            await shutdownWork.task.value
            return
        }
        pendingOpens.removeAll()
        routes.removeAll()
        managedStartupIDs.removeAll()
        legacyGoKey = nil
        let keys = Set(sessions.keys).union(startups.keys).union(stops.keys)
        let work = Shutdown(task: Task {
            await withTaskGroup(of: Void.self) { group in
                for key in keys { group.addTask { await self.stopSession(key) } }
            }
        })
        shutdownWork = work
        await work.task.value
        if shutdownWork?.id == work.id { shutdownWork = nil }
    }

    private func finish(_ work: Shutdown, for key: LanguageServerSessionKey) async {
        await work.task.value
        if stops[key]?.id == work.id { stops[key] = nil }
    }

    @discardableResult
    package func open(_ document: Document, workspace: URL?, configuration: LanguageServerConfiguration? = nil,
                      expectedSession: (key: LanguageServerSessionKey, id: UUID)? = nil) async throws -> LanguageServerSessionKey {
        guard let launch = LanguageServerLaunch(document: document, workspace: workspace, configuration: configuration) else {
            throw LSPConnectionError.unsupportedDocument
        }
        if let expectedSession, expectedSession.key != launch.key { throw LSPConnectionError.staleDocument }
        return try await open(document, launch: launch, sessionID: expectedSession?.id)
    }

    package func open(_ document: Document) async throws {
        if let key = legacyGoKey, let legacy = sessions[key],
           LSPDocumentSync.documentLanguage(for: document) == .go, Self.supports(document) {
            _ = try await open(document, launch: legacy.launch)
        } else {
            _ = try await open(document, workspace: nil)
        }
    }

    private func open(_ document: Document, launch: LanguageServerLaunch, sessionID: UUID? = nil) async throws -> LanguageServerSessionKey {
        let key = launch.key
        let id = document.id
        let pending = PendingOpen(key: key, document: document)
        pendingOpens[id] = pending
        defer {
            if pendingOpens[id]?.id == pending.id { pendingOpens[id] = nil }
        }
        let session = try await ensure(launch, opening: pending, sessionID: sessionID)
        try Task.checkCancellation()
        if let previous = routes[id]?.key, previous != key {
            try? await sessions[previous]?.connection.close(id)
        }
        guard let latest = pendingOpens[id], latest.id == pending.id else { throw CancellationError() }
        routes[id] = Route(key: key, document: latest.document)
        do {
            try await session.connection.open(latest.document)
            guard let updated = pendingOpens[id], updated.id == pending.id else { throw CancellationError() }
            if updated.document.revision > latest.document.revision {
                await session.connection.change(updated.document)
            }
        } catch {
            if routes[id]?.key == key, pendingOpens[id]?.id == pending.id { routes[id] = nil }
            throw error
        }
        return key
    }

    package func change(_ document: Document) async {
        if var pending = pendingOpens[document.id], document.fileURL == pending.document.fileURL,
           LSPDocumentSync.languageID(for: document) == LSPDocumentSync.languageID(for: pending.document),
           document.revision > pending.document.revision {
            pending.document = document
            pendingOpens[document.id] = pending
        }
        guard let route = routes[document.id], route.matches(document) else { return }
        await sessions[route.key]?.connection.change(document)
    }

    package func save(_ document: Document) async throws { try await session(for: document).connection.save(document) }

    package func close(_ id: DocumentID) async throws {
        pendingOpens[id] = nil
        guard let route = routes.removeValue(forKey: id), let session = sessions[route.key] else { return }
        try await session.connection.close(id)
    }

    package func capabilities(for document: Document) async -> LSPServerCapabilities? {
        guard let session = try? session(for: document), await session.connection.isConnected else { return nil }
        return session.capabilities
    }

    private func session(for document: Document? = nil, supporting feature: LSPFeature? = nil) throws -> Session {
        let key: LanguageServerSessionKey?
        if let document {
            if let route = routes[document.id] {
                key = route.matches(document) ? route.key : nil
            } else if let legacyGoKey, Self.supports(document), LSPDocumentSync.documentLanguage(for: document) == .go {
                key = legacyGoKey
                routes[document.id] = Route(key: legacyGoKey, document: document)
            } else {
                key = nil
            }
        } else {
            key = legacyGoKey ?? (sessions.count == 1 ? sessions.keys.first : nil)
        }
        guard let key, let session = sessions[key] else { throw LSPConnectionError.disconnected(nil) }
        if let feature, !session.capabilities.supports(feature) { throw LSPConnectionError.unsupportedCapability }
        return session
    }

    package func didChangeFiles(_ urls: [URL]) async throws {
        let urls = Set(urls.map(LSPFileURI.canonicalURL))
        var failure: Error?
        for (key, session) in sessions {
            let uris = urls.filter { $0.isInside(key.root) }.map(LSPFileURI.encode).sorted()
            guard !uris.isEmpty else { continue }
            do {
                try await session.connection.notify("workspace/didChangeWatchedFiles", params: .object([
                    "changes": .array(uris.map { .object(["uri": .string($0), "type": .integer(2)]) }),
                ]))
            } catch { failure = error }
        }
        if let failure { throw failure }
    }

    package func definition(document: Document, offset: Int) async throws -> [LSPLocation] {
        let result: DefinitionResult? = try await at("textDocument/definition", feature: .definition, document: document, offset: offset)
        return result?.locations ?? []
    }

    package func references(
        document: Document, offset: Int, includeDeclaration: Bool
    ) async throws -> [LSPLocation] {
        try await at("textDocument/references", feature: .references, document: document, offset: offset, params: [
            "context": .object(["includeDeclaration": .bool(includeDeclaration)]),
        ]) ?? []
    }

    package func hover(document: Document, offset: Int) async throws -> LSPHover? {
        try await at("textDocument/hover", feature: .hover, document: document, offset: offset)
    }

    package func completion(document: Document, offset: Int, triggerCharacter: String? = nil) async throws -> [LSPCompletionItem] {
        let trigger = triggerCharacter.map { JSONValue.object(["triggerKind": .integer(2), "triggerCharacter": .string($0)]) }
            ?? .object(["triggerKind": .integer(1)])
        let result: LSPCompletionResult? = try await at(
            "textDocument/completion", feature: .completion, document: document, offset: offset, params: ["context": trigger]
        )
        return result?.items ?? []
    }

    package func signatureHelp(document: Document, offset: Int, triggerCharacter: String? = nil, retrigger: Bool = false,
                               activeSignatureHelp: LSPSignatureHelp? = nil) async throws -> LSPSignatureHelp? {
        var context: [String: JSONValue] = [
            "triggerKind": .integer(triggerCharacter == nil ? (retrigger ? 3 : 1) : 2),
            "isRetrigger": .bool(retrigger),
        ]
        if let triggerCharacter { context["triggerCharacter"] = .string(triggerCharacter) }
        if let activeSignatureHelp { context["activeSignatureHelp"] = try .from(activeSignatureHelp) }
        return try await at("textDocument/signatureHelp", feature: .signatureHelp, document: document, offset: offset,
                            params: ["context": .object(context)])
    }

    package func prepareCallHierarchy(document: Document, offset: Int) async throws -> [LSPCallHierarchyItem] {
        try await session(for: document, supporting: .callHierarchy).connection.prepareCallHierarchy(document: document, offset: offset)
    }

    package func incomingCalls(item: LSPCallHierarchyItem, document: Document? = nil) async throws -> [LSPCallHierarchyIncomingCall] {
        try await session(for: document, supporting: .callHierarchy).connection.incomingCalls(item: item)
    }

    package func outgoingCalls(item: LSPCallHierarchyItem, document: Document? = nil) async throws -> [LSPCallHierarchyOutgoingCall] {
        try await session(for: document, supporting: .callHierarchy).connection.outgoingCalls(item: item)
    }

    package func prepareTypeHierarchy(document: Document, offset: Int) async throws -> [LSPTypeHierarchyItem] {
        try await session(for: document, supporting: .typeHierarchy).connection.prepareTypeHierarchy(document: document, offset: offset)
    }

    package func supertypes(item: LSPTypeHierarchyItem, document: Document? = nil) async throws -> [LSPTypeHierarchyItem] {
        try await session(for: document, supporting: .typeHierarchy).connection.supertypes(item: item)
    }

    package func subtypes(item: LSPTypeHierarchyItem, document: Document? = nil) async throws -> [LSPTypeHierarchyItem] {
        try await session(for: document, supporting: .typeHierarchy).connection.subtypes(item: item)
    }

    package func documentSymbols(document: Document) async throws -> [LSPDocumentSymbol] {
        let result: DocumentSymbolResult? = try await session(for: document, supporting: .documentSymbol).connection
            .request("textDocument/documentSymbol", document: document, params: [:])
        return result?.symbols ?? []
    }

    package func workspaceSymbols(query: String, document: Document? = nil) async throws -> [LSPSymbolInformation] {
        let result: [LSPSymbolInformation]? = try await session(for: document, supporting: .workspaceSymbol).connection
            .request("workspace/symbol", params: .object(["query": .string(query)]))
        return result ?? []
    }

    package func rename(document: Document, offset: Int, newName: String) async throws -> LSPWorkspaceEdit? {
        try await at("textDocument/rename", feature: .rename, document: document, offset: offset, params: ["newName": .string(newName)])
    }

    package func format(document: Document) async throws -> [LSPTextEdit] {
        let config = document.editorConfig
        let tabSize = config?.indentSize ?? config?.tabWidth ?? 4
        let result: [LSPTextEdit]? = try await session(for: document, supporting: .documentFormatting).connection
            .request("textDocument/formatting", document: document, params: [
                "options": .object(["tabSize": .integer(tabSize), "insertSpaces": .bool(config?.indentStyle == .space)]),
            ])
        return result ?? []
    }

    package func formatIfAvailable(document: Document) async throws -> [LSPTextEdit]? {
        do { return try await format(document: document) }
        catch LSPConnectionError.disconnected { return nil }
        catch LSPConnectionError.unsupportedCapability { return nil }
        catch LSPConnectionError.response(-32601, _) { return nil }
    }

    package func codeActions(document: Document, range: LSPRange, diagnostics: [LSPDiagnostic]) async throws -> [LSPCodeAction] {
        let result: [LSPCodeAction]? = try await session(for: document, supporting: .codeAction).connection
            .request("textDocument/codeAction", document: document, params: [
                "range": try .from(range),
                "context": .object(["diagnostics": try .from(diagnostics)]),
            ])
        return result ?? []
    }

    package func resolve(_ action: LSPCodeAction, document: Document? = nil) async throws -> LSPCodeAction {
        let session = try session(for: document, supporting: .codeAction)
        guard action.data != nil, session.capabilities.resolvesCodeActions else { return action }
        return try await session.connection.request("codeAction/resolve", params: .from(action),
                                                    uri: document?.fileURL.map(LSPFileURI.encode))
    }

    package func execute(_ command: LSPCommand, document: Document? = nil) async throws {
        var params: [String: JSONValue] = ["command": .string(command.command)]
        if let arguments = command.arguments { params["arguments"] = .array(arguments) }
        let _: JSONValue = try await session(for: document, supporting: .executeCommand).connection
            .request("workspace/executeCommand", params: .object(params))
    }

    package func inlayHints(document: Document, range: LSPRange) async throws -> [LSPInlayHint] {
        let result: [LSPInlayHint]? = try await session(for: document, supporting: .inlayHint).connection
            .request("textDocument/inlayHint", document: document, params: ["range": try .from(range)])
        return result ?? []
    }

    package func semanticTokens(document: Document) async throws -> [SemanticTokenSpan] {
        let session = try session(for: document)
        guard let legend = session.capabilities.semanticLegend else { return [] }
        let result: LSPSemanticTokens? = try await session.connection.request(
            "textDocument/semanticTokens/full", document: document, params: [:]
        )
        return try result?.spans(in: document.content, legend: legend, encoding: session.capabilities.positionEncoding) ?? []
    }

    private func at<T: Decodable & Sendable>(
        _ method: String, feature: LSPFeature, document: Document, offset: Int, params: [String: JSONValue] = [:]
    ) async throws -> T {
        try await session(for: document, supporting: feature).connection
            .request(method, document: document, offset: offset, params: params)
    }

    private struct InitializeResult: Decodable, Sendable {
        let capabilities: JSONValue
    }

    private static let goConfiguration: JSONValue = .object([
        "semanticTokens": .bool(true),
        "hints": .object([
            "assignVariableTypes": .bool(true),
            "compositeLiteralFields": .bool(true),
            "constantValues": .bool(true),
            "parameterNames": .bool(true),
            "rangeVariableTypes": .bool(true),
        ]),
    ])

    private static let clientCapabilities: JSONValue = .object([
        "general": .object(["positionEncodings": .array([.string("utf-16"), .string("utf-8")])]),
        "window": .object(["workDoneProgress": .bool(true)]),
        "workspace": .object([
            "workspaceFolders": .bool(true), "configuration": .bool(true), "applyEdit": .bool(true),
            "workspaceEdit": .object(["documentChanges": .bool(true), "failureHandling": .string("transactional")]),
        ]),
        "textDocument": .object([
            "synchronization": .object(["didSave": .bool(true), "dynamicRegistration": .bool(false)]),
            "callHierarchy": .object(["dynamicRegistration": .bool(false)]),
            "typeHierarchy": .object(["dynamicRegistration": .bool(false)]),
            "definition": .object(["linkSupport": .bool(true)]),
            "documentSymbol": .object(["hierarchicalDocumentSymbolSupport": .bool(true)]),
            "hover": .object(["contentFormat": .array([.string("plaintext"), .string("markdown")])]),
            "completion": .object([
                "contextSupport": .bool(true),
                "completionItem": .object(["snippetSupport": .bool(false), "insertReplaceSupport": .bool(true)]),
            ]),
            "signatureHelp": .object([
                "contextSupport": .bool(true),
                "signatureInformation": .object([
                    "documentationFormat": .array([.string("plaintext"), .string("markdown")]),
                    "parameterInformation": .object(["labelOffsetSupport": .bool(true)]),
                    "activeParameterSupport": .bool(true),
                ]),
            ]),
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
