import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP

@MainActor
final class LanguageSupportModule: EditorModule {
    static let panelID = PanelID("outline")

    struct Action {
        let descriptor: CommandDescriptor
        let modifiers: NSEvent.ModifierFlags

        init(_ id: CommandID, _ title: String, _ key: String? = nil, modifiers: NSEvent.ModifierFlags = .command) {
            descriptor = CommandDescriptor(id: id, title: title, shortcut: key, category: "Language",
                                           keywords: id == .formatDocument ? ["formatter", "gofmt", "prettier", "rustfmt", "black"] : ["LSP", "Go"], shortcutDisplay: shortcutDisplay(key, modifiers: modifiers))
            self.modifiers = modifiers
        }
    }

    static let actions = [
        Action(.goToDefinition, "Go to Definition", String(UnicodeScalar(NSF12FunctionKey)!), modifiers: []),
        Action(.findReferences, "Find References", String(UnicodeScalar(NSF12FunctionKey)!), modifiers: .shift),
        Action(.hoverDocumentation, "Hover Documentation", " ", modifiers: .option),
        Action(.showOutline, "Document Outline", "O", modifiers: [.command, .shift]),
        Action(.workspaceSymbols, "Workspace Symbols…", "t"),
        Action(.renameSymbol, "Rename Symbol…", String(UnicodeScalar(NSF2FunctionKey)!), modifiers: []),
        Action(.formatDocument, "Format Document", "F", modifiers: [.option, .shift]),
        Action(.codeActions, "Code Actions…", "."),
        Action(.toggleInlayHints, "Toggle Inlay Hints"),
        Action(.configureGopls, "Configure gopls Path…"),
    ]
    static let callHierarchyActions = [
        Action(.showIncomingCalls, "Incoming Calls"),
        Action(.showOutgoingCalls, "Outgoing Calls"),
    ]
    static let typeHierarchyActions = [
        Action(.showSupertypes, "Supertypes"),
        Action(.showSubtypes, "Subtypes"),
    ]
    static var allActions: [Action] { actions + callHierarchyActions + typeHierarchyActions }

    let id = ModuleID.languageSupport.rawValue

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let focusedEditor: () -> EditorViewController?
    private var editor: EditorViewController? { focusedEditor() }
    private weak var window: NSWindow?
    private let settings: ModuleSettingsStore
    private let isEditorVisible: () -> Bool
    private let prefersWorkspaceRoot: () -> Bool
    private let navigate: (LSPLocation) -> Void
    private let revealPanel: () -> Void
    private let isPanelVisible: () -> Bool
    private let isSymbolInspectorVisible: () -> Bool
    private let updateSymbol: (InspectorViewController.Symbol?) -> Void
    private let updateDocumentSymbols: (Document?, [LSPDocumentSymbol]) -> Void
    private let updateDiagnostics: (String?, [BottomDrawerViewController.Diagnostic], Int, Int) -> Void
    private let dismissFilePicker: () -> Void

    private var context: ModuleContext?
    private var subscription: EventBus.Token?
    private var controller: OutlineViewController?
    private var picker: QuickOpenPanel?
    private var session: LanguageServerManager?
    private var root: URL?
    private var sessionToken: UUID?
    private var configuredPath: String?
    private var ready = false
    private var status: String?
    private var startupFailure: String?
    private var openedDocuments: [DocumentID: String] = [:]
    private var diagnostics: [String: [LSPDiagnostic]] = [:]

    private var pendingContextUpdate = false
    private var sessionTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var decorationsTask: Task<Void, Never>?
    private var inspectionTask: Task<Void, Never>?
    private var cachedDocumentSymbols: (id: DocumentID, revision: Int, url: URL, symbols: [LSPDocumentSymbol])?
    private var inspectionRequest: (documentID: DocumentID, revision: Int, offset: Int)?
    private weak var presentedEditor: EditorViewController?
    private var presentedPaneID: PaneID?
    private var presentedDocumentID: DocumentID?
    private var commandTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?

    init(editor: @escaping () -> EditorViewController?, window: NSWindow?, settings: ModuleSettingsStore,
         isEditorVisible: @escaping () -> Bool,
         prefersWorkspaceRoot: @escaping () -> Bool,
         navigate: @escaping (LSPLocation) -> Void, revealPanel: @escaping () -> Void,
         isPanelVisible: @escaping () -> Bool,
         isSymbolInspectorVisible: @escaping () -> Bool,
         updateSymbol: @escaping (InspectorViewController.Symbol?) -> Void,
         updateDocumentSymbols: @escaping (Document?, [LSPDocumentSymbol]) -> Void = { _, _ in },
         updateDiagnostics: @escaping (String?, [BottomDrawerViewController.Diagnostic], Int, Int) -> Void,
         dismissFilePicker: @escaping () -> Void) {
        focusedEditor = editor
        self.window = window
        self.settings = settings
        self.isEditorVisible = isEditorVisible
        self.prefersWorkspaceRoot = prefersWorkspaceRoot
        self.navigate = navigate
        self.revealPanel = revealPanel
        self.isPanelVisible = isPanelVisible
        self.isSymbolInspectorVisible = isSymbolInspectorVisible
        self.updateSymbol = updateSymbol
        self.updateDocumentSymbols = updateDocumentSymbols
        self.updateDiagnostics = updateDiagnostics
        self.dismissFilePicker = dismissFilePicker
    }

    func activate(context: ModuleContext) async throws {
        self.context = context
        let outline = OutlineViewController()
        outline.onNavigate = navigate
        outline.onModeChange = { [weak self] mode in
            if mode == .outline { self?.scheduleDecorations() }
        }
        controller = outline
        context.panels.register(PanelDescriptor(id: Self.panelID, placement: .auxiliary,
                                                title: L10n.text("Document Outline"), icon: "list.bullet.indent") { outline })
        subscription = context.events.subscribe { [weak self] in self?.handle($0) }
        updateFocusedEditor(context.documents)
        scheduleContextUpdate()
    }

    func deactivate() {
        if let subscription { context?.events.unsubscribe(subscription) }
        context?.panels.unregister(Self.panelID)
        clearEditorDecorations()
        presentedEditor?.dismissHover()
        presentedEditor = nil
        presentedPaneID = nil
        presentedDocumentID = nil
        context = nil
        controller = nil
        subscription = nil
        dismissPicker()
        commandTask?.cancel()
        decorationsTask?.cancel()
        syncTask?.cancel()
        sessionTask?.cancel()
        pendingContextUpdate = false
        let running = detachSession()
        let reconciling = sessionTask
        shutdownTask = Task {
            await running?.shutdown()
            await reconciling?.value
        }
    }

    func waitForShutdown() async {
        await shutdownTask?.value
    }

    func dismissPicker() {
        picker?.dismiss()
        picker = nil
    }

    func updatePickerSurface() {
        picker?.surfaceMode = settings.glassSurfaceMode
    }

    func refreshOutline() {
        if controller?.mode == .outline { scheduleDecorations() }
    }

    private func handle(_ event: EditorEvent) {
        guard let context else { return }
        switch event {
        case .moduleSettingsChanged(.inlayHints):
            if !settings.inlayHintsEnabled {
                for document in context.documents.documents where LanguageServerManager.supports(document) {
                    editor?.setInlayHints([], for: document.id, revision: document.revision)
                }
            }
            scheduleDecorations()
        case .moduleSettingsChanged(.goplsPath):
            scheduleContextUpdate()
        case .workspaceOpened, .documentOpened:
            scheduleContextUpdate()
        case .documentClosed(let id):
            enqueueSync { module, server in
                do { try await module.closeDocument(id, on: server) }
                catch { module.reportBackground(error) }
            }
            scheduleContextUpdate()
        case .paneFocusChanged:
            updateFocusedEditor(context.documents)
        case .activeDocumentChanged:
            if let document = context.documents.activeDocument, let url = document.fileURL,
               let owner = openedDocuments.first(where: { $0.value == LSPFileURI.encode(url) })?.key,
               owner != document.id, diagnostics.removeValue(forKey: LSPFileURI.encode(url)) != nil {
                publishDiagnostics()
            }
            updateFocusedEditor(context.documents)
            scheduleContextUpdate()
        case let .documentLanguageChanged(id):
            if id == context.documents.activeDocumentID { invalidateFocusedLanguage() }
            scheduleContextUpdate()
        case let .documentFileURLChanged(id):
            if id == context.documents.activeDocumentID { invalidateFocusedLanguage() }
            enqueueSync { module, server in
                do { try await module.closeDocument(id, on: server) }
                catch { module.reportBackground(error) }
            }
            scheduleContextUpdate()
        case let .documentContentChanged(id, revision):
            guard let document = context.documents.document(id: id), document.revision == revision,
                  let url = document.fileURL, LanguageServerManager.supports(document) else { return }
            if diagnostics.removeValue(forKey: LSPFileURI.encode(url)) != nil { publishDiagnostics() }
            if let root, Self.contains(url, in: root) {
                controller?.invalidateHierarchy()
                enqueueSync { module, server in
                    if module.openedDocuments[id] == LSPFileURI.encode(url),
                       let latest = module.context?.documents.document(id: id), latest.revision == revision {
                        await server.change(latest)
                    }
                }
            }
            if id == context.documents.activeDocumentID { scheduleDecorations() }
        case let .documentSaved(id, _, languageChanged):
            if languageChanged, id == context.documents.activeDocumentID { invalidateFocusedLanguage() }
            if let document = context.documents.document(id: id), let url = document.fileURL,
               let root, Self.contains(url, in: root), LanguageServerManager.supports(document) {
                enqueueSync { module, server in
                    do {
                        try await server.save(document)
                        guard module.session === server, !Task.isCancelled else { return }
                        module.openedDocuments[id] = LSPFileURI.encode(url)
                    } catch {
                        module.reportBackground(error)
                    }
                }
            }
            scheduleContextUpdate()
        default:
            break
        }
    }

    private func updateFocusedEditor(_ documents: DocumentStore) {
        let paneID = documents.paneTree.focusedPaneID
        let document = documents.activeDocument
        guard paneID != presentedPaneID || document?.id != presentedDocumentID else { return }
        let paneChanged = paneID != presentedPaneID
        let documentChanged = document?.id != presentedDocumentID
        presentedPaneID = paneID
        presentedDocumentID = document?.id
        if paneChanged { presentedEditor?.dismissHover() }
        presentedEditor = editor
        commandTask?.cancel()
        clearSymbolInspection()
        if documentChanged {
            controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a Go file to see its symbols."))
        }
        if let document, let symbols = documentSymbols(for: document) {
            updateDocumentSymbols(document, symbols)
        }
        showActiveDiagnostics()
        if documentChanged { scheduleDecorations() }
        else { refreshSymbolInspection() }
    }

    private func invalidateFocusedLanguage() {
        commandTask?.cancel()
        editor?.dismissHover()
        clearDocumentSymbols()
        clearSymbolInspection()
        controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a Go file to see its symbols."))
        showActiveDiagnostics()
    }

    func scheduleContextUpdate() {
        pendingContextUpdate = true
        guard sessionTask == nil else { return }
        sessionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sessionTask = nil }
            while self.pendingContextUpdate, !Task.isCancelled, let context = self.context {
                self.pendingContextUpdate = false
                let active = context.documents.activeDocument
                let workspace = context.workspace.rootURL
                let preferWorkspace = self.prefersWorkspaceRoot()
                let previousRoot = self.root
                let goFiles = context.documents.documents.filter(LanguageServerManager.supports).compactMap(\.fileURL)
                let root = await Task.detached(priority: .userInitiated) { () -> URL? in
                    guard active?.allowsLanguageAutomation != false || !goFiles.isEmpty else { return nil }
                    if !preferWorkspace, active.map(LanguageServerManager.supports) != true,
                       let previousRoot, goFiles.contains(where: { Self.contains($0, in: previousRoot) }) {
                        return previousRoot
                    }
                    let activeFile = active.flatMap { LanguageServerManager.supports($0) ? $0.fileURL : nil }
                    return Self.workspaceRoot(file: activeFile, folder: workspace, preferWorkspace: preferWorkspace)
                        ?? goFiles.lazy.compactMap { LanguageServerManager.workspaceRoot(for: $0) }.first
                }.value
                guard !Task.isCancelled, !self.pendingContextUpdate else { continue }
                await self.reconcileSession(for: root)
            }
        }
    }

    nonisolated static func workspaceRoot(file: URL?, folder: URL?, preferWorkspace: Bool) -> URL? {
        if preferWorkspace, let workspaceRoot = LanguageServerManager.workspaceRoot(for: nil, workspace: folder) {
            return workspaceRoot
        }
        return LanguageServerManager.workspaceRoot(for: file, workspace: folder)
    }

    private func reconcileSession(for desiredRoot: URL?) async {
        let path = settings.goplsPath
        if let desiredRoot, desiredRoot == root, path == configuredPath, ready {
            synchronizeOpenDocuments()
            scheduleDecorations()
            return
        }
        // A final tab close can also remove the root. Deliver queued close
        // notifications before ending the connection for that workspace.
        await syncTask?.value
        guard !pendingContextUpdate, !Task.isCancelled else { return }
        let previousSession = detachSession()
        await previousSession?.shutdown()
        guard let desiredRoot, context != nil, !pendingContextUpdate, !Task.isCancelled else { return }

        root = desiredRoot
        configuredPath = path
        status = "gopls starting"
        startupFailure = nil
        publishDiagnostics()

        let token = UUID()
        sessionToken = token
        let (events, continuation) = AsyncStream<LSPServerEvent>.makeStream()
        eventTask = Task { [weak self] in
            for await event in events {
                self?.receive(event, token: token)
            }
        }
        let manager = LanguageServerManager(onEvent: { event in
            continuation.yield(event)
        }, applyEdit: { [weak self] edit in
            guard let self else { return LSPApplyEditResult(applied: false, failureReason: L10n.text("The editor has closed.")) }
            return await self.applyServerEdit(edit, token: token)
        })
        session = manager
        do {
            guard let executable = await LanguageServerManager.discover(configuredPath: path) else {
                let message = path.map { L10n.format("The configured gopls path is unavailable or not executable: %@", $0) }
                    ?? "gopls could not be found."
                throw Failure(message: message + " Update the Go Language Server path in Settings.")
            }
            try Task.checkCancellation()
            try await manager.start(root: desiredRoot, executable: executable)
            guard sessionToken == token, !Task.isCancelled else { return }
            ready = true
            status = "gopls"
            publishDiagnostics()
            synchronizeOpenDocuments()
            scheduleDecorations()
        } catch {
            guard sessionToken == token, !Task.isCancelled else { return }
            ready = false
            startupFailure = LocalizedIssue.message(error)
            status = "gopls unavailable"
            controller?.setItems([], for: .outline, emptyMessage: LocalizedIssue.message(error))
            publishDiagnostics()
        }
    }

    private func detachSession() -> LanguageServerManager? {
        let previousSession = session
        let hadScope = root != nil
        session = nil
        root = nil
        ready = false
        sessionToken = nil
        status = nil
        startupFailure = nil
        eventTask?.cancel()
        eventTask = nil
        syncTask?.cancel()
        syncTask = nil
        decorationsTask?.cancel()
        openedDocuments.removeAll()
        diagnostics.removeAll()
        clearDocumentSymbols()
        clearSymbolInspection()
        if hadScope {
            clearEditorDecorations()
            controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a Go file to see its symbols."))
            controller?.setItems([], for: .references, emptyMessage: L10n.text("Use Find References to look up a Go symbol."))
            controller?.setHierarchy([], title: "", emptyMessage: "Choose a call or type hierarchy from the Language menu.")
        }
        publishDiagnostics()
        return previousSession
    }

    private func synchronizeOpenDocuments() {
        enqueueSync { module, server in
            guard let root = module.root, let documents = module.context?.documents else { return }
            let active = documents.activeDocumentID
            var wanted: [String: Document] = [:]
            for document in documents.documents {
                guard let url = document.fileURL,
                      LanguageServerManager.supports(document), Self.contains(url, in: root) else { continue }
                let uri = LSPFileURI.encode(url)
                if wanted[uri] == nil || document.id == active ||
                    (wanted[uri]?.id != active && module.openedDocuments[document.id] == uri) {
                    wanted[uri] = document
                }
            }
            let wantedIDs = Set(wanted.values.map(\.id))
            do {
                for id in Array(module.openedDocuments.keys) where !wantedIDs.contains(id) {
                    try Task.checkCancellation()
                    try await module.closeDocument(id, on: server)
                    guard module.session === server, !Task.isCancelled else { return }
                }
                for (uri, document) in wanted {
                    try Task.checkCancellation()
                    if module.openedDocuments[document.id] != uri {
                        try await server.open(document)
                        guard module.session === server, !Task.isCancelled else { return }
                        module.openedDocuments[document.id] = uri
                    }
                }
            } catch {
                module.reportBackground(error)
            }
        }
    }

    private func closeDocument(_ id: DocumentID, on server: LanguageServerManager) async throws {
        guard let uri = openedDocuments[id] else { return }
        try await server.close(id)
        guard session === server, !Task.isCancelled else { return }
        openedDocuments[id] = nil
        if diagnostics.removeValue(forKey: uri) != nil { publishDiagnostics() }
    }

    private func enqueueSync(_ operation: @escaping @MainActor (LanguageSupportModule, LanguageServerManager) async -> Void) {
        guard ready, let token = sessionToken, let session else { return }
        let previous = syncTask
        syncTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.ready, self.sessionToken == token else { return }
            await operation(self, session)
        }
    }

    private nonisolated static func contains(_ url: URL, in root: URL) -> Bool {
        let filePath = LSPFileURI.canonicalURL(url).path
        let rootPath = root.path
        return filePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
    }

    private func receive(_ event: LSPServerEvent, token: UUID) {
        guard sessionToken == token, let context else { return }
        switch event {
        case let .diagnostics(report):
            guard let root, let url = LSPFileURI.decode(report.uri), Self.contains(url, in: root) else { return }
            let uri = LSPFileURI.encode(url)
            if let revision = report.version {
                let owner = openedDocuments.first(where: { $0.value == uri })?.key
                let original = owner.flatMap(context.documents.document(id:)) ??
                    context.documents.documents.first {
                        $0.isContentLoaded && $0.fileURL.map(LSPFileURI.encode) == uri
                    }
                if let original, revision != original.revision { return }
            }
            diagnostics[uri] = report.diagnostics.isEmpty ? nil : report.diagnostics
            publishDiagnostics()
        case .disconnected:
            ready = false
            status = "gopls disconnected"
            clearDocumentSymbols()
            clearSymbolInspection()
            startupFailure = "gopls disconnected. Run a Language command to reconnect."
            diagnostics.removeAll()
            clearEditorDecorations()
            publishDiagnostics()
        case .logMessage, .progress:
            break
        }
    }

    private func publishDiagnostics() {
        var errors = 0
        var warnings = 0
        var rows: [BottomDrawerViewController.Diagnostic] = []
        for uri in diagnostics.keys.sorted() {
            guard let values = diagnostics[uri] else { continue }
            let file = fileLabel(uri)
            for diagnostic in values.sorted(by: { Self.before($0.range, $1.range) }) {
                if diagnostic.severity == .error { errors += 1 }
                if diagnostic.severity == .warning { warnings += 1 }
                rows.append(.init(location: LSPLocation(uri: uri, range: diagnostic.range),
                                  file: file, message: diagnostic.message, severity: diagnostic.severity))
            }
        }
        updateDiagnostics(status, rows, errors, warnings)
        showActiveDiagnostics()
    }

    private func showActiveDiagnostics() {
        guard let document = context?.documents.activeDocument, let url = document.fileURL else { return }
        let values = LanguageServerManager.supports(document) ? diagnostics[LSPFileURI.encode(url)] ?? [] : []
        let rendered: [EditorDiagnostic]
        if values.isEmpty {
            rendered = []
        } else {
            let coordinates = TextCoordinateMap(lspText: document.content)
            rendered = values.compactMap { diagnostic in
                guard let range = diagnostic.range.utf16Range(using: coordinates) else { return nil }
                let severity: EditorDiagnostic.Severity
                switch diagnostic.severity {
                case .error: severity = .error
                case .warning: severity = .warning
                case .hint: severity = .hint
                case .information, nil: severity = .information
                }
                return EditorDiagnostic(range: range, severity: severity, message: diagnostic.message,
                                        source: diagnostic.source)
            }
        }
        editor?.setDiagnostics(rendered, for: document.id, revision: document.revision)
    }

    private func clearEditorDecorations() {
        guard let editor else { return }
        for document in context?.documents.documents ?? [] where LanguageServerManager.supports(document) {
            editor.setDiagnostics([], for: document.id, revision: document.revision)
            editor.setInlayHints([], for: document.id, revision: document.revision)
            editor.setSemanticTokens([], for: document.id, revision: document.revision, language: document.language)
        }
    }

    private func scheduleDecorations() {
        decorationsTask?.cancel()
        guard ready, let session, let token = sessionToken, let root,
              let document = context?.documents.activeDocument, let url = document.fileURL,
              LanguageServerManager.supports(document), Self.contains(url, in: root) else { return }

        refreshSymbolInspection()
        let cachedSymbols = documentSymbols(for: document)
        let wantsHints = settings.inlayHintsEnabled
        let sync = syncTask
        decorationsTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(220))
                await sync?.value
                try Task.checkCancellation()
            } catch { return }
            async let semantic = try? session.semanticTokens(document: document)
            async let hints = wantsHints ? Self.loadHints(session, document: document) : []
            async let symbols = Self.loadSymbols(session, document: document, cached: cachedSymbols)

            let outline = await symbols
            guard let self, self.isCurrent(document, token: token) else { return }
            if cachedSymbols == nil, let outline {
                self.cachedDocumentSymbols = (document.id, document.revision, url, outline)
                self.updateDocumentSymbols(document, outline)
                self.clearSymbolInspection()
                self.refreshSymbolInspection()
            }
            if self.isPanelVisible(), self.controller?.mode == .outline {
                let uri = LSPFileURI.encode(url)
                self.controller?.setItems((outline ?? []).map { self.outlineItem($0, uri: uri) },
                                          for: .outline, emptyMessage: L10n.text("No document symbols."))
            }
            let semanticTokens = await semantic
            guard self.isCurrent(document, token: token) else { return }
            if let semanticTokens {
                self.editor?.setSemanticTokens(semanticTokens, for: document.id, revision: document.revision,
                                               language: document.language)
            }
            let inlayHints = await hints
            guard self.isCurrent(document, token: token) else { return }
            self.editor?.setInlayHints(inlayHints, for: document.id, revision: document.revision)
        }
    }

    func refreshSymbolInspection() {
        guard isSymbolInspectorVisible(), isEditorVisible(), let editor, ready, let session, let token = sessionToken,
              let document = context?.documents.activeDocument, let url = document.fileURL,
              let root, LanguageServerManager.supports(document), Self.contains(url, in: root) else {
            clearSymbolInspection()
            return
        }

        let offset = editor.selectedUTF16Range.location
        if let request = inspectionRequest, request.documentID == document.id,
           request.revision == document.revision, request.offset == offset { return }
        clearSymbolInspection()
        inspectionRequest = (document.id, document.revision, offset)

        let sync = syncTask
        inspectionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(240)) }
            catch { return }
            await sync?.value
            guard let self, self.isCurrent(document, token: token), self.isSymbolInspectorVisible() else { return }

            let result = try? await session.hover(document: document, offset: offset)
            let symbols = self.documentSymbols(for: document) ?? []
            guard self.isCurrent(document, token: token), self.isSymbolInspectorVisible() else { return }

            let match = await Task.detached(priority: .utility) {
                Self.inspectSymbol(in: document, offset: offset, hover: result, symbols: symbols)
            }.value
            guard self.isCurrent(document, token: token), self.isSymbolInspectorVisible(), let match else { return }
            self.updateSymbol(.init(name: match.name, kind: match.kind, signature: match.signature,
                                    referenceCount: nil, offset: match.offset))
            let references = try? await session.references(document: document, offset: match.offset, includeDeclaration: true)
            guard self.isCurrent(document, token: token), self.isSymbolInspectorVisible() else { return }
            self.updateSymbol(.init(name: match.name, kind: match.kind, signature: match.signature,
                                    referenceCount: references?.count, offset: match.offset))
        }
    }

    private func clearSymbolInspection() {
        guard inspectionRequest != nil else { return }
        inspectionTask?.cancel()
        inspectionTask = nil
        inspectionRequest = nil
        updateSymbol(nil)
    }

    private nonisolated static func inspectSymbol(
        in document: Document, offset: Int, hover: LSPHover?, symbols: [LSPDocumentSymbol]
    ) -> (name: String, kind: String, signature: String, offset: Int)? {
        let coordinates = TextCoordinateMap(lspText: document.content)
        guard let position = coordinates.exactPosition(atUTF16Offset: offset) else { return nil }
        let cursor = LSPPosition(line: position.line, character: position.utf16Column)

        let nearest = documentSymbol(containing: cursor, in: symbols)
        if let hover, let range = hover.range?.utf16Range(using: coordinates), range.length > 0 {
            let name = (document.content as NSString).substring(with: range)
            let signature = hoverSignature(hover.text)
            let kind = nearest.flatMap { $0.name == name ? symbolKind($0.kind) : nil }
                ?? hoverKind(signature)
            return (name, kind, signature, offset)
        }
        guard let symbol = nearest, let declaration = symbol.selectionRange.start.utf16Offset(using: coordinates)
        else { return nil }
        let signature = symbol.selectionRange.start <= cursor && cursor < symbol.selectionRange.end
            ? hover.map { hoverSignature($0.text) }.flatMap { $0.isEmpty ? nil : $0 }
            : nil
        return (symbol.name, symbolKind(symbol.kind), signature ?? symbol.detail ?? "", declaration)
    }

    private nonisolated static func hoverSignature(_ text: String) -> String {
        let signature: String
        if text.hasPrefix("```"), let firstNewline = text.firstIndex(of: "\n") {
            signature = String(text[text.index(after: firstNewline)...].components(separatedBy: "```")[0])
        } else {
            signature = text.components(separatedBy: "\n\n")[0]
        }
        return String(signature.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
    }

    private nonisolated static func hoverKind(_ signature: String) -> String {
        if signature.hasPrefix("func (") { return L10n.text("Method") }
        switch signature.split(whereSeparator: \.isWhitespace).first {
        case "func": return L10n.text("Function")
        case "type": return L10n.text("Type")
        case "var": return L10n.text("Variable")
        case "const": return L10n.text("Constant")
        case "field": return L10n.text("Field")
        case "package": return L10n.text("Package")
        default: return L10n.text("Symbol")
        }
    }

    private nonisolated static func symbolKind(_ kind: Int) -> String {
        switch kind {
        case 2, 4: return L10n.text("Package")
        case 5: return L10n.text("Class")
        case 6: return L10n.text("Method")
        case 7: return L10n.text("Property")
        case 8: return L10n.text("Field")
        case 9: return L10n.text("Constructor")
        case 11: return L10n.text("Interface")
        case 12: return L10n.text("Function")
        case 13: return L10n.text("Variable")
        case 14: return L10n.text("Constant")
        case 23: return L10n.text("Struct")
        case 26: return L10n.text("Type Parameter")
        default: return L10n.text("Symbol")
        }
    }

    private nonisolated static func loadHints(_ session: LanguageServerManager, document: Document) async -> [EditorInlayHint] {
        let coordinates = TextCoordinateMap(lspText: document.content)
        guard let end = coordinates.exactPosition(atUTF16Offset: document.content.utf16.count),
              let hints = try? await session.inlayHints(document: document, range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: end.line, character: end.utf16Column))) else { return [] }
        return hints.compactMap { hint in
            guard let offset = hint.position.utf16Offset(using: coordinates) else { return nil }
            let kind: EditorInlayHint.Kind = hint.kind == 1 ? .type : hint.kind == 2 ? .parameter : .other
            return EditorInlayHint(utf16Offset: offset, label: hint.label, kind: kind,
                                  paddingLeft: hint.paddingLeft ?? false, paddingRight: hint.paddingRight ?? false)
        }
    }

    func documentSymbols(for document: Document) -> [LSPDocumentSymbol]? {
        guard let cached = cachedDocumentSymbols,
              cached.id == document.id, cached.revision == document.revision,
              cached.url == document.fileURL else { return nil }
        return cached.symbols
    }

    private func clearDocumentSymbols() {
        cachedDocumentSymbols = nil
        updateDocumentSymbols(nil, [])
    }

    private nonisolated static func loadSymbols(
        _ session: LanguageServerManager, document: Document, cached: [LSPDocumentSymbol]?
    ) async -> [LSPDocumentSymbol]? {
        if let cached { return cached }
        return try? await session.documentSymbols(document: document)
    }

    private func isCurrent(_ document: Document, token: UUID? = nil) -> Bool {
        guard !Task.isCancelled, let current = context?.documents.activeDocument,
              current.id == document.id, current.revision == document.revision,
              current.fileURL == document.fileURL, current.language == document.language else { return false }
        return token == nil || sessionToken == token
    }

    private func readySession() async throws -> LanguageServerManager {
        if sessionTask == nil, !ready { scheduleContextUpdate() }
        await sessionTask?.value
        await syncTask?.value
        try Task.checkCancellation()
        guard ready, let session else {
            throw Failure(message: startupFailure ?? L10n.text("Open a Go file or a folder containing go.mod or go.work first."))
        }
        return session
    }

    func goFormattingProvider(for document: Document) -> DocumentFormatter.GoProvider? {
        guard settings.isEnabled(.languageSupport), document.language == .go, LanguageServerManager.supports(document),
              ready, let session, let token = sessionToken, openedDocuments[document.id] != nil else { return nil }
        return { [weak self] in
            await self?.syncTask?.value
            try Task.checkCancellation()
            guard let self, self.sessionToken == token, self.ready else { return nil }
            guard let edits = try await session.formatIfAvailable(document: document) else { return nil }
            return try await Task.detached(priority: .userInitiated) {
                let validated = try LSPTextEditApplier.resolve(textEdits: edits, in: document.content)
                let nativeEdits = validated.map { EditorTextEdit(range: $0.range, newText: $0.newText) }
                guard let config = document.editorConfig, config.hasSavePolicy else { return nativeEdits }
                let formatted = NSMutableString(string: document.content)
                for edit in nativeEdits.reversed() { formatted.replaceCharacters(in: edit.range, with: edit.newText) }
                let adjusted = config.applyingSavePolicy(to: formatted as String)
                if adjusted.utf8.elementsEqual((formatted as String).utf8) { return nativeEdits }
                return EditorTextEdit.difference(from: document.content as NSString, to: adjusted as NSString).map { [$0] } ?? []
            }.value
        }
    }

    func run(_ command: CommandID, offset: Int? = nil) {
        switch command {
        case .showOutline:
            revealPanel()
            controller?.show(.outline)
        case .toggleInlayHints:
            settings.inlayHintsEnabled.toggle()
        case .configureGopls:
            configurePath()
        case .workspaceSymbols:
            showWorkspaceSymbols()
        default:
            guard isEditorVisible(), let editor, let document = context?.documents.activeDocument,
                  document.language == .go, document.fileURL != nil else {
                report(Failure(message: L10n.text("Open a Go source file to use this command.")))
                return
            }
            switch command {
            case .findReferences:
                revealPanel()
                controller?.setItems([], for: .references, emptyMessage: L10n.text("Finding references…"))
                controller?.show(.references)
            case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
                revealPanel()
                controller?.setHierarchy([], title: "", emptyMessage: "Finding related symbols…")
                controller?.show(.hierarchy)
            default:
                break
            }
            let selection = offset.map { NSRange(location: $0, length: 0) } ?? editor.selectedUTF16Range
            commandTask?.cancel()
            commandTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let session = try await self.readySession()
                    guard self.isCurrent(document), let token = self.sessionToken else { return }
                    try await self.perform(command, session: session, token: token, document: document,
                                           editor: editor, selection: selection)
                } catch is CancellationError {
                    return
                } catch {
                    guard self.isCurrent(document) else { return }
                    switch command {
                    case .findReferences:
                        self.controller?.setItems([], for: .references, emptyMessage: LocalizedIssue.message(error))
                    case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
                        self.controller?.setHierarchy([], title: "", emptyMessage: LocalizedIssue.message(error))
                    default:
                        break
                    }
                    self.report(error)
                }
            }
        }
    }

    private func perform(_ command: CommandID, session: LanguageServerManager, token: UUID, document: Document,
                         editor: EditorViewController, selection: NSRange) async throws {
        let offset = selection.location
        switch command {
        case .goToDefinition:
            let locations = try await session.definition(document: document, offset: offset)
            guard isCurrent(document, token: token) else { return }
            if let location = locations.first { navigate(location) }
            else { editor.showHover(L10n.text("No definition found."), atUTF16Offset: offset) }
        case .findReferences:
            let locations = try await session.references(document: document, offset: offset, includeDeclaration: true)
            guard isCurrent(document, token: token) else { return }
            let groups = Dictionary(grouping: locations, by: \.uri)
            let rows = groups.keys.sorted().map { uri in
                let items = (groups[uri] ?? []).sorted { Self.before($0.range, $1.range) }.map {
                    OutlineViewController.Item(Self.positionLabel($0.range), icon: "arrow.turn.down.right", location: $0)
                }
                return OutlineViewController.Item(fileLabel(uri), icon: "doc", children: items)
            }
            controller?.setItems(rows, for: .references, emptyMessage: L10n.text("No references found."))
        case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
            try await showHierarchy(command, session: session, token: token, document: document, offset: offset)
        case .hoverDocumentation:
            let hover = try await session.hover(document: document, offset: offset)
            guard isCurrent(document, token: token) else { return }
            let diagnostics = diagnosticsAt(selection, in: document)
            let text = ([hover?.text].compactMap { $0 } + diagnostics.map(\.message)).joined(separator: "\n\n")
            editor.showHover(text.isEmpty ? L10n.text("No documentation available.") : text, atUTF16Offset: offset)
        case .renameSymbol:
            let name = await prompt(title: L10n.text("Rename Symbol"), button: L10n.text("Rename"), placeholder: L10n.text("New name"))
            guard let name, !name.isEmpty, isCurrent(document, token: token), let context else { return }
            let applier = WorkspaceEditApplier(documents: context.documents, editor: editor)
            let snapshot = applier.snapshot()
            let edit = try await session.rename(document: document, offset: offset, newName: name)
            guard let edit, isCurrent(document, token: token) else { return }
            let changed = try await applier.apply(edit, to: snapshot, actionName: L10n.text("Rename Symbol")) {
                self.isCurrent(document, token: token)
            }
            await notifyDiskChanges(changed, session: session)
        case .codeActions:
            guard let range = LSPRange(utf16Range: selection, in: document.content), let context else { return }
            let applier = WorkspaceEditApplier(documents: context.documents, editor: editor)
            let snapshot = applier.snapshot()
            let actions = try await session.codeActions(document: document, range: range,
                                                        diagnostics: diagnosticsAt(selection, in: document))
            guard isCurrent(document, token: token) else { return }
            guard let action = chooseCodeAction(actions, offset: offset) else { return }
            guard isCurrent(document, token: token) else { return }
            let resolved: LSPCodeAction
            if action.edit == nil, action.data != nil {
                resolved = try await session.resolve(action)
            } else {
                resolved = action
            }
            guard isCurrent(document, token: token) else { return }
            if let reason = resolved.disabled?.reason { throw Failure(message: reason) }
            if let edit = resolved.edit {
                let changed = try await applier.apply(edit, to: snapshot, actionName: resolved.title) {
                    self.isCurrent(document, token: token)
                }
                await notifyDiskChanges(changed, session: session)
            }
            guard sessionToken == token else { return }
            try Task.checkCancellation()
            if let command = resolved.command { try await session.execute(command) }
        default:
            break
        }
    }

    private func diagnosticsAt(_ selection: NSRange, in document: Document) -> [LSPDiagnostic] {
        guard let url = document.fileURL, let values = diagnostics[LSPFileURI.encode(url)], !values.isEmpty else { return [] }
        let coordinates = TextCoordinateMap(lspText: document.content)
        return values.filter { diagnostic in
            guard let range = diagnostic.range.utf16Range(using: coordinates) else { return false }
            return range.location <= NSMaxRange(selection) && selection.location <= NSMaxRange(range)
        }
    }

    private func applyServerEdit(_ edit: LSPWorkspaceEdit, token: UUID) async -> LSPApplyEditResult {
        guard sessionToken == token, let session, let context, let editor else {
            return LSPApplyEditResult(applied: false, failureReason: L10n.text("The Go workspace has changed."))
        }
        let applier = WorkspaceEditApplier(documents: context.documents, editor: editor)
        do {
            let changed = try await applier.apply(edit, to: applier.snapshot(), actionName: L10n.text("Code Action")) {
                self.sessionToken == token
            }
            await notifyDiskChanges(changed, session: session)
            return LSPApplyEditResult(applied: true)
        } catch {
            return LSPApplyEditResult(applied: false, failureReason: LocalizedIssue.message(error))
        }
    }

    private func notifyDiskChanges(_ urls: [URL], session: LanguageServerManager) async {
        guard !urls.isEmpty else { return }
        do { try await session.didChangeFiles(urls) }
        catch { reportBackground(error) }
    }

    private func outlineItem(_ symbol: LSPDocumentSymbol, uri: String) -> OutlineViewController.Item {
        .init(symbol.name, detail: symbol.detail, icon: Self.symbolIcon(symbol.kind),
              location: LSPLocation(uri: uri, range: symbol.selectionRange),
              children: (symbol.children ?? []).map { outlineItem($0, uri: uri) })
    }

    private func showHierarchy(_ command: CommandID, session: LanguageServerManager, token: UUID,
                               document: Document, offset: Int) async throws {
        let title = L10n.text(Self.allActions.first { $0.descriptor.id == command }?.descriptor.title ?? "Hierarchy")
        let items: [OutlineViewController.Item]
        switch command {
        case .showIncomingCalls, .showOutgoingCalls:
            let roots = try await session.prepareCallHierarchy(document: document, offset: offset)
            items = roots.map { item in
                hierarchyItem(item, token: token) { session, item in
                    if command == .showIncomingCalls {
                        return try await session.incomingCalls(item: item).map(\.from)
                    }
                    return try await session.outgoingCalls(item: item).map(\.to)
                }
            }
        default:
            let roots = try await session.prepareTypeHierarchy(document: document, offset: offset)
            items = roots.map { item in
                hierarchyItem(item, token: token) { session, item in
                    if command == .showSupertypes { return try await session.supertypes(item: item) }
                    return try await session.subtypes(item: item)
                }
            }
        }
        guard isCurrent(document, token: token) else { return }
        controller?.setHierarchy(items, title: title, emptyMessage: L10n.text("No hierarchy at the selected position."))
    }

    private func hierarchyItem<Symbol: HierarchySymbol>(
        _ symbol: Symbol, token: UUID, ancestors: [LSPLocation] = [],
        loadRelated: @escaping @MainActor (LanguageServerManager, Symbol) async throws -> [Symbol]
    ) -> OutlineViewController.Item {
        let location = LSPLocation(uri: symbol.uri, range: symbol.selectionRange)
        if ancestors.contains(location) {
            return .init(symbol.name, detail: L10n.text("Already in this branch"), icon: "arrow.uturn.backward", location: location)
        }
        return .init(symbol.name, detail: symbol.detail ?? fileLabel(symbol.uri),
                     icon: Self.symbolIcon(symbol.kind), location: location) { [weak self] in
            guard let self, self.ready, self.sessionToken == token, let session = self.session else {
                throw Failure(message: L10n.text("Run the hierarchy command again to refresh these results."))
            }
            await self.syncTask?.value
            try Task.checkCancellation()
            let items = try await loadRelated(session, symbol)
            guard self.sessionToken == token else { throw CancellationError() }
            return items.map {
                self.hierarchyItem($0, token: token, ancestors: ancestors + [location], loadRelated: loadRelated)
            }
        }
    }

    private func showWorkspaceSymbols() {
        guard let window else { return }
        if picker?.isVisible == true {
            dismissPicker()
            return
        }
        dismissFilePicker()
        let panel = QuickOpenPanel(relativeTo: window, source: .symbols { [weak self] query in
            guard let self else { throw CancellationError() }
            let server = try await self.readySession()
            let token = self.sessionToken
            let symbols = try await server.workspaceSymbols(query: query)
            guard self.sessionToken == token else { throw CancellationError() }
            return symbols.map { symbol in
                QuickOpenPanel.Result(title: symbol.name, detail: self.fileLabel(symbol.location.uri),
                                      icon: .init(symbol: Self.symbolIcon(symbol.kind)),
                                      open: { [weak self] in self?.navigate(symbol.location) })
            }
        })
        panel.onDismiss = { [weak self] in
            if self?.isEditorVisible() == true { self?.editor?.focus() }
        }
        picker = panel
        updatePickerSurface()
        panel.present(in: window)
    }

    private func chooseCodeAction(_ actions: [LSPCodeAction], offset: Int) -> LSPCodeAction? {
        guard let window else { return nil }
        if actions.isEmpty {
            editor?.showHover(L10n.text("No code actions available."), atUTF16Offset: offset)
            return nil
        }
        let menu = NSMenu(title: L10n.text("Code Actions"))
        menu.autoenablesItems = false
        var chosen: LSPCodeAction?
        for action in actions {
            let item = CodeActionMenuItem(title: action.title) { chosen = action }
            item.isEnabled = action.disabled == nil
            item.toolTip = action.disabled?.reason
            menu.addItem(item)
        }
        var point = NSEvent.mouseLocation
        if let textView = window.firstResponder as? NSTextView {
            let rect = textView.firstRect(forCharacterRange: NSRange(location: offset, length: 0), actualRange: nil)
            if !rect.isEmpty { point = NSPoint(x: rect.minX, y: rect.minY) }
        }
        menu.popUp(positioning: nil, at: point, in: nil)
        return chosen
    }

    private func configurePath() {
        let value = settings.goplsPath ?? ""
        Task { [weak self] in
            guard let self, let path = await self.prompt(title: L10n.text("Configure gopls Path"), button: L10n.text("Save"),
                                                         placeholder: L10n.text("Discover automatically"), value: value) else { return }
            guard self.context != nil else { return }
            self.settings.goplsPath = path
        }
    }

    private func prompt(title: String, button: String, placeholder: String, value: String = "") async -> String? {
        guard let window, window.attachedSheet == nil else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: L10n.text("Cancel"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = placeholder
        field.stringValue = value
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn
                    ? field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            }
        }
    }

    private func fileLabel(_ uri: String) -> String {
        guard let url = LSPFileURI.decode(uri) else { return uri }
        if let root, Self.contains(url, in: root) {
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            return String(url.path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private static func before(_ lhs: LSPRange, _ rhs: LSPRange) -> Bool {
        (lhs.start.line, lhs.start.character) < (rhs.start.line, rhs.start.character)
    }

    private static func positionLabel(_ range: LSPRange) -> String {
        "\(UInt(max(0, range.start.line)) + 1):\(UInt(max(0, range.start.character)) + 1)"
    }

    static func symbolIcon(_ kind: Int) -> String {
        switch kind {
        case 5, 11, 23: return "cube"
        case 6, 9, 12: return "function"
        case 7, 8, 13, 14: return "textformat"
        default: return "circle"
        }
    }

    private func report(_ error: Error) {
        guard let window, window.attachedSheet == nil else { return }
        LocalizedIssue.alert(error).beginSheetModal(for: window)
    }

    private func reportBackground(_ error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        NSLog("gopls: %@", LocalizedIssue.message(error))
    }
}

nonisolated func documentSymbol(containing cursor: LSPPosition, in symbols: [LSPDocumentSymbol]) -> LSPDocumentSymbol? {
    for symbol in symbols where symbol.range.start <= cursor && cursor < symbol.range.end {
        return documentSymbol(containing: cursor, in: symbol.children ?? []) ?? symbol
    }
    return nil
}

private protocol HierarchySymbol {
    var name: String { get }
    var detail: String? { get }
    var kind: Int { get }
    var uri: String { get }
    var selectionRange: LSPRange { get }
}

extension LSPCallHierarchyItem: HierarchySymbol {}
extension LSPTypeHierarchyItem: HierarchySymbol {}

private final class CodeActionMenuItem: NSMenuItem {
    private let choose: () -> Void

    init(title: String, choose: @escaping () -> Void) {
        self.choose = choose
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() { choose() }
}

extension CommandID {
    static let goToDefinition = CommandID("language.definition")
    static let findReferences = CommandID("language.references")
    static let showIncomingCalls = CommandID("language.callHierarchy.incoming")
    static let showOutgoingCalls = CommandID("language.callHierarchy.outgoing")
    static let showSupertypes = CommandID("language.typeHierarchy.supertypes")
    static let showSubtypes = CommandID("language.typeHierarchy.subtypes")
    static let hoverDocumentation = CommandID("language.hover")
    static let showOutline = CommandID("language.outline")
    static let showDiagnostics = CommandID("language.diagnostics")
    static let workspaceSymbols = CommandID("language.workspaceSymbols")
    static let renameSymbol = CommandID("language.rename")
    static let formatDocument = CommandID("language.format")
    static let codeActions = CommandID("language.codeActions")
    static let toggleInlayHints = CommandID("language.toggleInlayHints")
    static let configureGopls = CommandID("language.configureGopls")

    var requiresGoSource: Bool {
        switch self {
        case .goToDefinition, .findReferences, .hoverDocumentation, .renameSymbol, .codeActions:
            return true
        case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
            return true
        default:
            return false
        }
    }
}
