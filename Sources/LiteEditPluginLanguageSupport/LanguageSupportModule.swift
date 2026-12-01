import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
import LiteEditSyntax

@MainActor
package final class LanguageSupportModule: EditorModule {
    package static let panelID = PanelID("outline")

    package struct Action {
        package let descriptor: CommandDescriptor
        package let modifiers: NSEvent.ModifierFlags

        package init(_ id: CommandID, _ title: String, _ key: String? = nil, modifiers: NSEvent.ModifierFlags = .command,
                     display: String? = nil) {
            descriptor = CommandDescriptor(id: id, title: title, shortcut: key, category: "Language",
                                           keywords: id == .formatDocument ? ["formatter", "gofmt", "prettier", "rustfmt", "black"] : ["LSP"],
                                           shortcutDisplay: display ?? shortcutDisplay(key, modifiers: modifiers))
            self.modifiers = modifiers
        }
    }

    package static let actions = [
        Action(.goToDefinition, "Go to Definition", DefinitionShortcut.key, modifiers: DefinitionShortcut.jump.modifiers,
               display: DefinitionShortcut.jump.display),
        Action(.peekDefinition, "Peek Definition", DefinitionShortcut.key, modifiers: DefinitionShortcut.peek.modifiers,
               display: DefinitionShortcut.peek.display),
        Action(.findReferences, "Find References", "j", modifiers: [.control, .shift]),
        Action(.showOutline, "Document Outline"),
        Action(.documentSymbolPicker, "Go to Symbol in Editor", "O", modifiers: [.command, .shift]),
        Action(.signatureHelp, "Signature Help", " ", modifiers: [.command, .shift]),
        Action(.completeCode, "Show Completions", " ", modifiers: .control, display: "⌃Space / ⌥Esc"),
        Action(.workspaceSymbols, "Workspace Symbols…", "t"),
        Action(.renameSymbol, "Rename Symbol…", "e", modifiers: [.control, .command], display: "⌃⌘E"),
        Action(.formatDocument, "Format Document", "F", modifiers: [.option, .shift]),
        Action(.codeActions, "Code Actions…", "."),
        Action(.toggleInlayHints, "Toggle Inlay Hints"),
        Action(.configureGopls, "Configure gopls Path…"),
        Action(.startLanguageServer, "Start Language Server"),
        Action(.stopLanguageServer, "Stop Language Server"),
    ]
    package static let callHierarchyActions = [
        Action(.showIncomingCalls, "Incoming Calls"),
        Action(.showOutgoingCalls, "Outgoing Calls"),
    ]
    package static let typeHierarchyActions = [
        Action(.showSupertypes, "Supertypes"),
        Action(.showSubtypes, "Subtypes"),
    ]
    package static var allActions: [Action] { actions + callHierarchyActions + typeHierarchyActions }

    package let id = ModuleID.languageSupport.rawValue

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let focusedEditor: () -> EditorViewController?
    private var editor: EditorViewController? { focusedEditor() }
    private weak var window: NSWindow?
    private let settings: ModuleSettingsStore
    private let isEditorVisible: () -> Bool
    private let navigate: (LSPLocation) -> Void
    private let navigateInDocument: (DocumentID, NSRange) -> Void
    private let revealPanel: () -> Void
    private let isPanelVisible: () -> Bool
    private let isSymbolInspectorVisible: () -> Bool
    private let updateSymbol: (InspectorViewController.Symbol?) -> Void
    private let updateDocumentSymbols: (Document?, [LSPDocumentSymbol]) -> Void
    private let updateDiagnostics: (String?, [BottomDrawerViewController.Diagnostic], Int, Int) -> Void
    private let floatingPickers: FloatingPickerCoordinator
    private let log: (String) -> Void
    private let canReview: () -> Bool
    private let showReview: (ReviewRequest, NSView?) -> Void
    private let idleTimeout: TimeInterval

    private struct Route: Equatable {
        let key: LanguageServerSessionKey
        let uri: String
        let configuration: LanguageServerConfiguration?
    }

    private struct LSPServerEventEnvelope: Sendable {
        let key: LanguageServerSessionKey
        let token: UUID
        let event: LSPServerEvent
    }

    private struct SessionWork {
        let token: UUID
        let task: Task<Void, Never>
    }

    private struct Demand {
        let date: Date
        let sequence: UInt64
    }

    private enum ServerStatus {
        case starting, ready, unavailable(String), disconnected

        var label: String {
            switch self {
            case .starting: return L10n.text("Starting")
            case .ready: return L10n.text("Ready")
            case .unavailable: return L10n.text("Unavailable")
            case .disconnected: return L10n.text("Disconnected")
            }
        }
    }

    private var context: ModuleContext?
    private weak var pluginHost: (any PluginHost)?
    private var subscription: EventBus.Token?
    private var controller: OutlineViewController?
    var outlineController: OutlineViewController? { controller }
    private var picker: QuickOpenPanel?
    private var pickerCommand: CommandID?
    private var session: LanguageServerManager?
    private var sessionTokens: [LanguageServerSessionKey: UUID] = [:]
    private var statuses: [LanguageServerSessionKey: ServerStatus] = [:]
    private var capabilities: [LanguageServerSessionKey: LSPServerCapabilities] = [:]
    private var wantedRoutes: [DocumentID: Route] = [:]
    private var openedRoutes: [DocumentID: Route] = [:]
    private var opening: [DocumentID: SessionWork] = [:]
    private var stopping: [LanguageServerSessionKey: SessionWork] = [:]
    private var diagnostics: [String: [LSPDiagnostic]] = [:]
    private var pendingDemand: [DocumentID: Demand] = [:]
    private var demandSequence: UInt64 = 0
    private var discardDemandThrough: [LanguageServerSessionKey: UInt64] = [:]
    private var lastLSPActivityDate: [LanguageServerSessionKey: Date] = [:]
    private var manuallyStopped: Set<LanguageServerSessionKey> = []
    private var idleTask: Task<Void, Never>?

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
    private var peekTask: Task<Void, Never>?
    private var peekDocumentID: DocumentID?
    private var shutdownTask: Task<Void, Never>?
    private var pickerTask: Task<Void, Never>?
    private var signatureTask: Task<Void, Never>?
    private var signatureHUD: SignatureHelpPanel?
    private var signatureCall: (documentID: DocumentID, opener: Int?, offset: Int)?
    private var signatureContext: LSPSignatureHelp?

    private var activeRoute: Route? {
        guard let id = context?.documents.activeDocumentID else { return nil }
        return wantedRoutes[id]
    }
    private var root: URL? { activeRoute?.key.root ?? context?.workspace.rootURL }
    private var sessionToken: UUID? { activeRoute.flatMap { sessionTokens[$0.key] } }
    private var ready: Bool {
        context?.documents.activeDocumentID.map(isReady) ?? false
    }

    package var canStopLanguageServer: Bool {
        guard let key = activeRoute?.key else { return false }
        return isRunning(key)
    }

    var hasRunningLanguageServers: Bool { statuses.keys.contains(where: isRunning) }

    private func isRunning(_ key: LanguageServerSessionKey) -> Bool {
        switch statuses[key] {
        case .starting, .ready: return true
        default: return false
        }
    }

    package var activeLanguageServerStatus: String? {
        guard let route = activeRoute, let status = statuses[route.key] else { return nil }
        if case .ready = status { return route.key.serverID }
        return L10n.format("%@ · %@", route.key.serverID, status.label)
    }

    private func isReady(_ id: DocumentID) -> Bool {
        guard let route = openedRoutes[id], wantedRoutes[id] == route, case .ready = statuses[route.key] else { return false }
        return true
    }

    func hoverIfReady(_ request: EditorHoverRequest) async -> EditorHoverInfo? {
        let document = request.document
        guard !request.isPassive || request.reference != nil,
              settings.lspStartupMode != .disabled, isReady(document.id), let session,
              let route = openedRoutes[document.id], let token = sessionTokens[route.key] else { return nil }
        func isStillReady() -> Bool {
            guard !Task.isCancelled, pluginHost?.isValid != false, settings.lspStartupMode != .disabled,
                  openedRoutes[document.id] == route, sessionTokens[route.key] == token, isReady(document.id),
                  let current = context?.documents.document(id: document.id) else { return false }
            return current.revision == document.revision && current.language == document.language && current.fileURL == document.fileURL
        }
        await syncTask?.value
        guard isStillReady() else { return nil }
        recordActivity(for: route.key)
        let offset = request.reference.flatMap { NSMaxRange($0.range) == request.offset ? $0.range.location : nil } ?? request.offset
        async let hover = try? session.hover(document: document, offset: offset)
        async let definition = try? session.definition(document: document, offset: offset)
        let (contents, locations) = await (hover, definition)
        guard isStillReady() else { return nil }
        let open = context?.documents.documents ?? []
        let result = await Task.detached(priority: .userInitiated) {
            var info = Self.hoverContent(contents)
            info.definitionLocations = (locations ?? []).prefix(8).compactMap {
                Self.hoverTarget($0, openDocuments: open)
            }
            return info
        }.value
        guard isStillReady(), !result.isEmpty else { return nil }
        return result
    }

    private nonisolated static func hoverContent(_ hover: LSPHover?) -> EditorHoverInfo {
        guard let hover else { return .init() }
        let raw = String(hover.text.prefix(16_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .init() }
        var signature: String?
        var documentation = raw
        if let fence = raw.range(of: "```"),
           let firstLine = raw[fence.upperBound...].firstIndex(of: "\n"),
           let closing = raw.range(of: "```", range: raw.index(after: firstLine)..<raw.endIndex) {
            signature = String(raw[raw.index(after: firstLine)..<closing.lowerBound])
            documentation = String(raw[..<fence.lowerBound]) + String(raw[closing.upperBound...])
        } else if case .string? = hover.contents["language"] {
            signature = raw
            documentation = ""
        } else if let firstLine = raw.split(separator: "\n").first,
                  firstLine.contains("(") && firstLine.contains(")") {
            signature = String(firstLine)
            documentation = String(raw.dropFirst(firstLine.count))
        }
        signature = signature.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap {
            $0.isEmpty ? nil : String($0.prefix(1_200))
        }
        documentation = documentation.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned = try? AttributedString(markdown: documentation, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            documentation = String(cleaned.characters)
        }
        let kind: SyntaxDocumentSymbol.Kind?
        if signature?.hasPrefix("func (") == true { kind = .method }
        else if let word = signature?.split(whereSeparator: \.isWhitespace).first(where: {
            ["func", "fn", "function", "def", "type", "interface", "class", "struct", "enum", "var", "const"].contains($0)
        }) {
            switch word {
            case "func", "fn", "function", "def": kind = .function
            case "type", "interface", "class", "struct", "enum": kind = .type
            case "var": kind = .variable
            default: kind = .constant
            }
        } else { kind = nil }
        return .init(signature: signature, symbolKind: kind, documentation: documentation.isEmpty ? nil : documentation)
    }

    private nonisolated static func hoverTarget(_ location: DocumentLocation, openDocuments: [Document]) -> EditorHoverTarget? {
        guard let url = FileDocumentURI.decode(location.uri) else { return nil }
        let source: String
        if let open = openDocuments.first(where: { $0.isContentLoaded && $0.fileURL.map(FileDocumentURI.encode) == location.uri }) {
            source = open.content
        } else {
            guard let stat = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  stat.isRegularFile == true, (stat.fileSize ?? Int.max) <= 16 * 1024 * 1024,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            source = text
        }
        let map = TextCoordinateMap(lspText: source)
        guard let literalRange = location.range.utf16Range(using: map) else { return nil }
        let line = location.range.start.line + 1
        let preview = map.lineRange(forOneBasedLine: line).map {
            (source as NSString).substring(with: NSRange(location: $0.location, length: min($0.length, 300)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""
        return .init(url: url, utf16Range: literalRange, line: line, preview: preview, navigationRange: location.range)
    }
    private var signatureTriggers: Set<String> {
        guard let key = activeRoute?.key, let capabilities = capabilities[key] else { return [] }
        return Set(capabilities.signatureTriggerCharacters + (signatureContext == nil ? [] : capabilities.signatureRetriggerCharacters))
    }

    package init(editor: @escaping () -> EditorViewController?, window: NSWindow?, settings: ModuleSettingsStore,
         isEditorVisible: @escaping () -> Bool,
         navigate: @escaping (LSPLocation) -> Void,
         navigateInDocument: @escaping (DocumentID, NSRange) -> Void = { _, _ in },
         revealPanel: @escaping () -> Void,
         isPanelVisible: @escaping () -> Bool,
         isSymbolInspectorVisible: @escaping () -> Bool,
         updateSymbol: @escaping (InspectorViewController.Symbol?) -> Void,
         updateDocumentSymbols: @escaping (Document?, [LSPDocumentSymbol]) -> Void = { _, _ in },
         updateDiagnostics: @escaping (String?, [BottomDrawerViewController.Diagnostic], Int, Int) -> Void,
         floatingPickers: FloatingPickerCoordinator? = nil, log: @escaping (String) -> Void = { _ in },
         canReview: @escaping () -> Bool = { false },
         showReview: @escaping (ReviewRequest, NSView?) -> Void = { _, _ in },
         idleTimeout: TimeInterval = 300) {
        focusedEditor = editor
        self.window = window
        self.settings = settings
        self.isEditorVisible = isEditorVisible
        self.navigate = navigate
        self.navigateInDocument = navigateInDocument
        self.revealPanel = revealPanel
        self.isPanelVisible = isPanelVisible
        self.isSymbolInspectorVisible = isSymbolInspectorVisible
        self.updateSymbol = updateSymbol
        self.updateDocumentSymbols = updateDocumentSymbols
        self.updateDiagnostics = updateDiagnostics
        self.floatingPickers = floatingPickers ?? FloatingPickerCoordinator()
        self.log = log
        self.canReview = canReview
        self.showReview = showReview
        self.idleTimeout = idleTimeout
    }

    package func activate(context: ModuleContext) async throws {
        activate(context: context, pluginHost: nil)
    }

    func activate(in host: any PluginHost) {
        activate(context: host.moduleContext, pluginHost: host)
    }

    private func activate(context: ModuleContext, pluginHost: (any PluginHost)?) {
        self.context = context
        self.pluginHost = pluginHost
        let outline = OutlineViewController()
        outline.onNavigate = navigate
        outline.canReview = canReview
        outline.onReview = { [weak self] locations, selected, source in
            self?.showReview(.source(locations, selected: selected), source)
        }
        outline.onModeChange = { [weak self] mode in
            guard mode == .outline, let self else { return }
            if let document = self.context?.documents.activeDocument { self.requestServer(for: document) }
            self.scheduleDecorations()
        }
        controller = outline
        let panel = PanelDescriptor(id: Self.panelID, placement: .auxiliary,
                                    title: L10n.text("Document Outline"), icon: "list.bullet.indent") { outline }
        if let pluginHost { pluginHost.registerPanel(panel) }
        else { context.panels.register(panel) }
        let (events, continuation) = AsyncStream<LSPServerEventEnvelope>.makeStream()
        eventTask = Task { [weak self] in
            for await message in events { self?.receive(message.event, from: message.key, token: message.token) }
        }
        session = LanguageServerManager(onSessionEvent: { key, token, event in
            continuation.yield(.init(key: key, token: token, event: event))
        }, applySessionEdit: { [weak self] key, token, edit in
            guard let self else {
                return LSPApplyEditResult(applied: false, failureReason: L10n.text("The editor has closed."))
            }
            return await self.applyServerEdit(edit, from: key, token: token)
        })
        if let pluginHost { subscription = pluginHost.subscribe { [weak self] in self?.handle($0) } }
        else { subscription = context.events.subscribe { [weak self] in self?.handle($0) } }
        updateFocusedEditor(context.documents)
        scheduleContextUpdate()
    }

    package func deactivate() {
        guard context != nil else { return }
        if let pluginHost {
            if let subscription { pluginHost.unsubscribe(subscription) }
        } else {
            if let subscription { context?.events.unsubscribe(subscription) }
            context?.panels.unregister(Self.panelID)
        }
        for id in wantedRoutes.keys {
            if let document = context?.documents.document(id: id) { clearEditorDecorations(for: document) }
        }
        presentedEditor?.dismissHover()
        presentedEditor = nil
        presentedPaneID = nil
        presentedDocumentID = nil
        context = nil
        pluginHost = nil
        controller = nil
        subscription = nil
        dismissPicker()
        commandTask?.cancel()
        peekTask?.cancel()
        decorationsTask?.cancel()
        syncTask?.cancel()
        sessionTask?.cancel()
        idleTask?.cancel()
        idleTask = nil
        pendingContextUpdate = false
        let running = session
        session = nil
        let openings = opening.values.map(\.task)
        openings.forEach { $0.cancel() }
        opening.removeAll()
        let stops = stopping.values.map(\.task)
        stopping.removeAll()
        eventTask?.cancel()
        eventTask = nil
        wantedRoutes.removeAll()
        openedRoutes.removeAll()
        statuses.removeAll()
        capabilities.removeAll()
        sessionTokens.removeAll()
        diagnostics.removeAll()
        pendingDemand.removeAll()
        discardDemandThrough.removeAll()
        lastLSPActivityDate.removeAll()
        manuallyStopped.removeAll()
        clearDocumentSymbols()
        clearSymbolInspection()
        publishDiagnostics()
        dismissSignatureHelp()
        let reconciling = sessionTask
        shutdownTask = Task {
            await running?.shutdown()
            await reconciling?.value
            for task in openings { await task.value }
            for task in stops { await task.value }
        }
    }

    package func waitForShutdown() async {
        await shutdownTask?.value
    }

    package func dismissPicker() {
        pickerTask?.cancel()
        pickerTask = nil
        picker?.dismiss()
        picker = nil
        pickerCommand = nil
    }

    package func updatePickerSurface() {
        picker?.surfaceMode = settings.glassSurfaceMode
        signatureHUD?.surfaceMode = settings.glassSurfaceMode
    }

    package func refreshOutline() {
        if controller?.mode == .outline { scheduleDecorations() }
    }

    private func handle(_ event: EditorEvent) {
        guard let context else { return }
        switch event {
        case .moduleSettingsChanged(.inlayHints):
            if !settings.inlayHintsEnabled {
                for document in context.documents.documents {
                    editor?.setInlayHints([], for: document.id, revision: document.revision)
                }
            }
            scheduleDecorations()
        case .moduleSettingsChanged(.goplsPath), .moduleSettingsChanged(.languageServers):
            scheduleContextUpdate()
        case .moduleSettingsChanged(.lspStartupMode):
            manuallyStopped.removeAll()
            switch settings.lspStartupMode {
            case .disabled:
                pendingDemand.removeAll()
                discardDemandThrough.removeAll()
                stopServers(Set(lastLSPActivityDate.keys))
                scheduleIdleCheck()
            case .onDemand:
                shutdownIdleServers()
            case .automatic:
                scheduleIdleCheck()
            }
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
            scheduleContextUpdate()
        case .activeDocumentChanged:
            if let document = context.documents.activeDocument, let url = document.fileURL,
               let owner = openedRoutes.first(where: { $0.value.uri == LSPFileURI.encode(url) })?.key,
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
                  document.isContentLoaded else { return }
            if let route = openedRoutes[id] ?? wantedRoutes[id] {
                recordActivity(for: route.key)
            }
            if let uri = openedRoutes[id]?.uri {
                if diagnostics.removeValue(forKey: uri) != nil { publishDiagnostics() }
                controller?.invalidateHierarchy()
                enqueueSync { module, server in
                    if module.openedRoutes[id]?.uri == uri,
                       let latest = module.context?.documents.document(id: id), latest.revision == revision {
                        await server.change(latest)
                    }
                }
            }
            if id == context.documents.activeDocumentID { scheduleDecorations() }
        case let .documentSaved(id, _, languageChanged):
            if languageChanged, id == context.documents.activeDocumentID { invalidateFocusedLanguage() }
            if let document = context.documents.document(id: id), let route = openedRoutes[id] {
                recordActivity(for: route.key)
                enqueueSync { module, server in
                    do {
                        guard module.openedRoutes[id] == route else { return }
                        try await server.save(document)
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
        dismissSignatureHelp()
        dismissPicker()
        presentedEditor = editor
        commandTask?.cancel()
        clearSymbolInspection()
        if documentChanged {
            controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a file to see its symbols."))
        }
        if let document, let symbols = documentSymbols(for: document) {
            updateDocumentSymbols(document, symbols)
        }
        publishDiagnostics()
        if documentChanged { scheduleDecorations() }
        else { refreshSymbolInspection() }
    }

    private func invalidateFocusedLanguage() {
        commandTask?.cancel()
        dismissSignatureHelp()
        editor?.dismissHover()
        clearDocumentSymbols()
        clearSymbolInspection()
        controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a file to see its symbols."))
        showActiveDiagnostics()
    }

    package func scheduleContextUpdate() {
        pendingContextUpdate = true
        guard sessionTask == nil else { return }
        sessionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sessionTask = nil }
            while self.pendingContextUpdate, !Task.isCancelled, let context = self.context {
                self.pendingContextUpdate = false
                guard self.settings.lspStartupMode != .disabled,
                      self.settings.lspStartupMode == .automatic ||
                        !self.pendingDemand.isEmpty || !self.lastLSPActivityDate.isEmpty else { return }
                let active = context.documents.activeDocumentID
                let workspace = context.workspace.rootURL
                let configurations = self.settings.languageServerConfigurations
                let legacyPath = self.settings.goplsPath
                let candidates = context.documents.documents.map { document in
                    let language = LanguageServerManager.effectiveLanguage(for: document)
                    return (document, Self.configuration(for: language, in: configurations, legacyGoPath: legacyPath))
                }
                let routes = await Task.detached(priority: .userInitiated) {
                    var chosen: [String: (DocumentID, Route)] = [:]
                    for (document, configuration) in candidates {
                        guard let file = document.fileURL,
                              let key = LanguageServerManager.sessionKey(for: document, workspace: workspace,
                                                                         configuration: configuration) else { continue }
                        let uri = LSPFileURI.encode(file)
                        if chosen[uri] == nil || document.id == active {
                            chosen[uri] = (document.id, Route(key: key, uri: uri, configuration: configuration))
                        }
                    }
                    return Dictionary(uniqueKeysWithValues: chosen.values)
                }.value
                guard !Task.isCancelled, !self.pendingContextUpdate else { continue }
                await self.reconcileRoutes(routes, workspace: workspace)
            }
        }
    }

    private func configuration(for language: DocumentLanguage) -> LanguageServerConfiguration? {
        Self.configuration(for: language, in: settings.languageServerConfigurations, legacyGoPath: settings.goplsPath)
    }

    private static func configuration(for language: DocumentLanguage, in configurations: [DocumentLanguage: LanguageServerConfiguration],
                                      legacyGoPath: String?) -> LanguageServerConfiguration? {
        if let configuration = configurations[language] {
            return configuration == LanguageServerConfiguration() ? nil : configuration
        }
        if language == .go, let path = legacyGoPath {
            return LanguageServerConfiguration(executablePath: path)
        }
        return nil
    }

    @discardableResult
    private func requestServer(for document: Document) -> Bool {
        let configuration = configuration(for: LanguageServerManager.effectiveLanguage(for: document))
        guard context?.documents.document(id: document.id) != nil,
              settings.isEnabled(.languageSupport), settings.lspStartupMode != .disabled,
              LanguageServerManager.supports(document, configuration: configuration) else { return false }
        if let route = wantedRoutes[document.id], route.configuration == configuration, isRunning(route.key),
           !pendingContextUpdate, openedRoutes[document.id] != nil || opening[document.id] != nil {
            recordActivity(for: route.key)
            return true
        }
        demandSequence += 1
        pendingDemand[document.id] = Demand(date: Date(), sequence: demandSequence)
        scheduleContextUpdate()
        return true
    }

    private func recordActivity(for key: LanguageServerSessionKey) {
        guard lastLSPActivityDate[key] != nil else { return }
        lastLSPActivityDate[key] = Date()
        if idleTask == nil { scheduleIdleCheck() }
    }

    private func scheduleIdleCheck() {
        idleTask?.cancel()
        idleTask = nil
        guard settings.lspStartupMode == .onDemand, let oldest = lastLSPActivityDate.values.min() else { return }
        let delay = max(0, oldest.addingTimeInterval(idleTimeout).timeIntervalSinceNow)
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.shutdownIdleServers()
        }
    }

    package func shutdownIdleServers() {
        guard settings.lspStartupMode == .onDemand else { return }
        let cutoff = Date().addingTimeInterval(-idleTimeout)
        let idle = lastLSPActivityDate.filter { $0.value <= cutoff }.keys
        stopServers(Set(idle))
        scheduleIdleCheck()
    }

    private func stopActiveServer() {
        if let id = context?.documents.activeDocumentID { pendingDemand[id] = nil }
        guard let key = activeRoute?.key else { return }
        if !pendingDemand.isEmpty { discardDemandThrough[key] = demandSequence }
        if settings.lspStartupMode == .automatic { manuallyStopped.insert(key) }
        stopServers([key])
        scheduleIdleCheck()
    }

    private func stopServers(_ keys: Set<LanguageServerSessionKey>) {
        guard !keys.isEmpty, let session else { return }
        if let key = peekDocumentID.flatMap({ wantedRoutes[$0]?.key }), keys.contains(key) {
            peekTask?.cancel()
        }
        if let key = activeRoute?.key, keys.contains(key) {
            commandTask?.cancel()
            decorationsTask?.cancel()
            if pickerCommand != .documentSymbolPicker { dismissPicker() }
            dismissSignatureHelp()
            editor?.dismissHover()
            clearDocumentSymbols()
            clearSymbolInspection()
            controller?.setItems([], for: .outline, emptyMessage: L10n.text("Open a file to see its symbols."))
            controller?.setItems([], for: .references, emptyMessage: L10n.text("No references found."))
            controller?.setHierarchy([], title: "", emptyMessage: L10n.text("Choose a call or type hierarchy from the Language menu."))
        }
        for (id, route) in Array(wantedRoutes) where keys.contains(route.key) {
            wantedRoutes[id] = nil
            openedRoutes[id] = nil
            opening.removeValue(forKey: id)?.task.cancel()
            diagnostics[route.uri] = nil
            if let document = context?.documents.document(id: id) { clearEditorDecorations(for: document) }
        }
        for key in keys {
            let hadSession = sessionTokens.removeValue(forKey: key) != nil
            lastLSPActivityDate[key] = nil
            statuses[key] = nil
            capabilities[key] = nil
            guard hadSession else { continue }
            let token = UUID()
            stopping[key] = SessionWork(token: token, task: Task { [weak self] in
                await session.stop(key)
                if self?.stopping[key]?.token == token { self?.stopping[key] = nil }
            })
        }
        publishDiagnostics()
    }

    private func reconcileRoutes(_ candidates: [DocumentID: Route], workspace: URL?) async {
        await syncTask?.value
        guard let session, !Task.isCancelled, !pendingContextUpdate, settings.lspStartupMode != .disabled else { return }
        let candidateKeys = Set(candidates.values.map(\.key))
        let reconfigured = Set(wantedRoutes.compactMap { id, previous -> LanguageServerSessionKey? in
            guard let candidate = candidates[id], candidate.key == previous.key,
                  candidate.configuration != previous.configuration else { return nil }
            return candidate.key
        })

        var demandByKey: [LanguageServerSessionKey: Date] = [:]
        for (id, demand) in pendingDemand {
            guard let key = candidates[id]?.key, demand.sequence > discardDemandThrough[key, default: 0] else { continue }
            demandByKey[key] = max(demand.date, demandByKey[key] ?? demand.date)
        }
        pendingDemand.removeAll()
        discardDemandThrough.removeAll()
        let retries = demandByKey.keys.filter { key in
            switch statuses[key] {
            case .unavailable, .disconnected: return true
            default: return false
            }
        }
        let activityToRestore = lastLSPActivityDate.filter { reconfigured.contains($0.key) }
        let retired = Set(lastLSPActivityDate.keys).subtracting(candidateKeys).union(reconfigured).union(retries)
        stopServers(retired)
        lastLSPActivityDate.merge(activityToRestore, uniquingKeysWith: max)
        lastLSPActivityDate.merge(demandByKey, uniquingKeysWith: max)
        manuallyStopped.formIntersection(candidateKeys)
        manuallyStopped.subtract(demandByKey.keys)
        if settings.lspStartupMode == .automatic {
            let now = Date()
            for key in candidateKeys.subtracting(manuallyStopped) where lastLSPActivityDate[key] == nil {
                lastLSPActivityDate[key] = now
            }
        }

        let routes = candidates.filter { lastLSPActivityDate[$0.value.key] != nil }
        let previous = wantedRoutes
        wantedRoutes = routes
        scheduleIdleCheck()
        for (id, route) in previous where routes[id] != route {
            opening.removeValue(forKey: id)?.task.cancel()
            do { try await closeDocument(id, on: session) }
            catch { reportBackground(error) }
        }
        guard self.session === session, !Task.isCancelled, !pendingContextUpdate else { return }
        for (id, route) in wantedRoutes where openedRoutes[id] == nil && opening[id] == nil {
            if case .unavailable = statuses[route.key] { continue }
            if case .disconnected = statuses[route.key] { continue }
            if sessionTokens[route.key] == nil { sessionTokens[route.key] = UUID() }
            guard let sessionToken = sessionTokens[route.key] else { continue }
            if statuses[route.key] == nil { statuses[route.key] = .starting }
            let priorStop = stopping[route.key]?.task
            let token = UUID()
            let task = Task { [weak self] in
                await priorStop?.value
                guard let self else { return }
                await self.openDocument(id, route: route, workspace: workspace, on: session, token: sessionToken)
                if self.opening[id]?.token == token { self.opening[id] = nil }
            }
            opening[id] = SessionWork(token: token, task: task)
        }
        publishDiagnostics()
        scheduleDecorations()
    }

    private func openDocument(_ id: DocumentID, route: Route, workspace: URL?, on server: LanguageServerManager,
                              token: UUID) async {
        guard !Task.isCancelled, sessionTokens[route.key] == token, wantedRoutes[id] == route,
              let document = context?.documents.document(id: id) else { return }
        do {
            let key = try await server.open(document, workspace: workspace, configuration: route.configuration,
                                            expectedSession: (route.key, token))
            guard session === server, sessionTokens[key] == token, !Task.isCancelled else { return }
            guard let latest = context?.documents.document(id: id), latest.language == document.language,
                  latest.fileURL == document.fileURL, route.key == key else {
                try await server.close(id)
                return
            }
            let capabilities = await server.capabilities(for: document)
            guard session === server, sessionTokens[key] == token, wantedRoutes[id] == route,
                  isRunning(key), !Task.isCancelled else { return }
            guard let capabilities else {
                receive(.disconnected, from: key, token: token)
                return
            }
            self.capabilities[key] = capabilities
            openedRoutes[id] = route
            if let latest = context?.documents.document(id: id), latest.revision != document.revision {
                await server.change(latest)
            }
            guard sessionTokens[key] == token, isRunning(key), !Task.isCancelled else { return }
            if case .ready = statuses[key] { publishDiagnostics() }
            else { updateStatus(.ready, for: key) }
            if context?.documents.activeDocumentID == id { scheduleDecorations() }
        } catch {
            guard !Task.isCancelled, session === server, sessionTokens[route.key] == token else { return }
            switch error {
            case LSPConnectionError.disconnected:
                receive(.disconnected, from: route.key, token: token)
            case LSPConnectionError.staleDocument:
                scheduleContextUpdate()
            default:
                reportBackground(error, serverID: route.key.serverID)
            }
        }
    }

    private func closeDocument(_ id: DocumentID, on server: LanguageServerManager) async throws {
        if let route = openedRoutes.removeValue(forKey: id) {
            if diagnostics.removeValue(forKey: route.uri) != nil { publishDiagnostics() }
            if let document = context?.documents.document(id: id) { clearEditorDecorations(for: document) }
        }
        try await server.close(id)
    }

    private func enqueueSync(_ operation: @escaping @MainActor (LanguageSupportModule, LanguageServerManager) async -> Void) {
        guard let session else { return }
        let previous = syncTask
        syncTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.session === session else { return }
            await operation(self, session)
        }
    }

    private nonisolated static func contains(_ url: URL, in root: URL) -> Bool {
        let filePath = LSPFileURI.canonicalURL(url).path
        let rootPath = root.path
        return filePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
    }

    private func receive(_ event: LSPServerEvent, from key: LanguageServerSessionKey, token: UUID) {
        guard pluginHost?.isValid != false, sessionTokens[key] == token, let context else { return }
        switch event {
        case let .diagnostics(report):
            guard let url = LSPFileURI.decode(report.uri), Self.contains(url, in: key.root) else { return }
            let uri = LSPFileURI.encode(url)
            guard let owner = wantedRoutes.first(where: { $0.value.key == key && $0.value.uri == uri })?.key,
                  let document = context.documents.document(id: owner),
                  report.version.map({ $0 == document.revision }) ?? true else { return }
            diagnostics[uri] = report.diagnostics.isEmpty ? nil : report.diagnostics
            publishDiagnostics()
        case .starting:
            guard case .starting = statuses[key] else { return }
            updateStatus(.starting, for: key)
        case .ready:
            guard case .starting = statuses[key] else { return }
            updateStatus(.ready, for: key)
        case let .unavailable(detail):
            updateStatus(.unavailable(detail), for: key)
        case .disconnected:
            guard isRunning(key) else { return }
            capabilities[key] = nil
            for (id, route) in Array(openedRoutes) where route.key == key {
                openedRoutes[id] = nil
                diagnostics[route.uri] = nil
                if let document = context.documents.document(id: id) { clearEditorDecorations(for: document) }
            }
            if activeRoute?.key == key {
                clearDocumentSymbols()
                clearSymbolInspection()
                dismissSignatureHelp()
            }
            updateStatus(.disconnected, for: key)
        case let .logMessage(message):
            log(L10n.format("LSP · %@ · %@", key.serverID, message))
        case .progress:
            break
        }
    }

    private func updateStatus(_ status: ServerStatus, for key: LanguageServerSessionKey) {
        statuses[key] = status
        let detail: String
        if case let .unavailable(message) = status {
            detail = L10n.format("%@ · %@", status.label, message)
        } else {
            detail = status.label
        }
        log(L10n.format("LSP · %@ · %@", key.serverID, "\(key.root.lastPathComponent) · \(detail)"))
        publishDiagnostics()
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
        updateDiagnostics(activeLanguageServerStatus, rows, errors, warnings)
        showActiveDiagnostics()
    }

    private func showActiveDiagnostics() {
        guard let document = context?.documents.activeDocument, let url = document.fileURL else { return }
        let values = openedRoutes[document.id]?.uri == LSPFileURI.encode(url)
            ? diagnostics[LSPFileURI.encode(url)] ?? [] : []
        if values.isEmpty { setDiagnostics([], for: document); return }
        let coordinates = TextCoordinateMap(lspText: document.content)
        let rendered: [PluginDecoration] = values.compactMap { diagnostic in
            guard let range = diagnostic.range.utf16Range(using: coordinates) else { return nil }
            return .diagnostic(range: range, severity: diagnostic.severity ?? .information,
                               message: diagnostic.message, source: diagnostic.source)
        }
        setDiagnostics(rendered, for: document)
    }

    private func setDiagnostics(_ decorations: [PluginDecoration], for document: Document) {
        if let pluginHost {
            pluginHost.publishDecorations(decorations, for: PluginDocumentRevision(document))
        } else {
            let diagnostics: [EditorDiagnostic] = decorations.compactMap { decoration in
                guard case let .diagnostic(range, severity, message, source) = decoration,
                      let editorSeverity = EditorDiagnostic.Severity(rawValue: severity.rawValue) else { return nil }
                return EditorDiagnostic(range: range, severity: editorSeverity, message: message, source: source)
            }
            editor?.setDiagnostics(diagnostics, for: document.id, revision: document.revision)
        }
    }

    private func clearEditorDecorations(for document: Document) {
        setDiagnostics([], for: document)
        editor?.setInlayHints([], for: document.id, revision: document.revision)
        editor?.setSemanticTokens([], for: document.id, revision: document.revision, language: document.language)
    }

    private func scheduleDecorations() {
        decorationsTask?.cancel()
        guard ready, let session, let token = sessionToken,
              let document = context?.documents.activeDocument, let url = document.fileURL else { return }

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

    package func refreshSymbolInspection() {
        guard isSymbolInspectorVisible(), isEditorVisible(), let editor, ready, let session, let token = sessionToken,
              let document = context?.documents.activeDocument else {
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
            if let key = self.activeRoute?.key { self.recordActivity(for: key) }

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

    package func documentSymbols(for document: Document) -> [LSPDocumentSymbol]? {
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
        guard !Task.isCancelled, pluginHost?.isValid != false, let current = context?.documents.activeDocument,
              current.id == document.id, current.revision == document.revision,
              current.fileURL == document.fileURL, current.language == document.language else { return false }
        return token == nil || sessionToken == token
    }

    private func readySession(for id: DocumentID) async throws -> LanguageServerManager {
        guard pluginHost?.isValid != false, settings.lspStartupMode != .disabled else { throw CancellationError() }
        await sessionTask?.value
        await opening[id]?.task.value
        await syncTask?.value
        try Task.checkCancellation()
        guard isReady(id), let session else {
            if let key = wantedRoutes[id]?.key, case let .unavailable(detail) = statuses[key] {
                throw Failure(message: L10n.format("%@ · %@", key.serverID, detail))
            }
            throw Failure(message: L10n.text("Open a file with an enabled language server."))
        }
        return session
    }

    package func formattingProvider(for document: Document, allowsBackground: Bool = false) -> DocumentFormatter.ServerProvider? {
        guard settings.isEnabled(.languageSupport), settings.lspStartupMode != .disabled,
              settings.lspStartupMode == .automatic || isReady(document.id),
              LanguageServerManager.supports(document, configuration: configuration(for: LanguageServerManager.effectiveLanguage(for: document))) else { return nil }
        return { [weak self] in
            guard let self else { return nil }
            let session = try? await self.readySession(for: document.id)
            if allowsBackground {
                guard let current = self.context?.documents.document(id: document.id),
                      current.revision == document.revision, current.fileURL == document.fileURL else { return nil }
            } else {
                guard self.isCurrent(document) else { return nil }
            }
            try Task.checkCancellation()
            guard let session else { return nil }
            if let key = self.wantedRoutes[document.id]?.key { self.recordActivity(for: key) }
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

    package func run(_ command: CommandID, offset: Int? = nil,
                     pickerIntent: FloatingPickerCoordinator.Intent? = nil) {
        switch command {
        case .startLanguageServer, .restartLanguageServer:
            guard let document = context?.documents.activeDocument else { return }
            if command == .restartLanguageServer { stopActiveServer() }
            requestServer(for: document)
        case .stopLanguageServer:
            stopActiveServer()
        case .showOutline:
            revealPanel()
            controller?.show(.outline)
        case .toggleInlayHints:
            if let key = activeRoute?.key { recordActivity(for: key) }
            settings.inlayHintsEnabled.toggle()
        case .configureGopls:
            configurePath()
        case .workspaceSymbols:
            showWorkspaceSymbols(intent: pickerIntent)
        case .documentSymbolPicker:
            showDocumentSymbolPicker(intent: pickerIntent)
        case .signatureHelp:
            requestSignatureHelp()
        case .completeCode:
            showCompletions(intent: pickerIntent)
        case .hoverDocumentation:
            guard let editor else { return }
            editor.requestHoverDocumentation(atUTF16Offset: offset ?? editor.selectedUTF16Range.location,
                                             emptyMessage: L10n.text("No documentation available."))
        default:
            guard isEditorVisible(), let editor, let document = context?.documents.activeDocument,
                  requestServer(for: document) else {
                report(Failure(message: L10n.text("Open a file with an enabled language server.")))
                return
            }
            switch command {
            case .findReferences:
                revealPanel()
                controller?.setItems([], for: .references, emptyMessage: L10n.text("Finding references…"))
                controller?.show(.references)
            case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
                revealPanel()
                controller?.setHierarchy([], title: "", emptyMessage: L10n.text("Finding related symbols…"))
                controller?.show(.hierarchy)
            default:
                break
            }
            let selection = offset.map { NSRange(location: $0, length: 0) } ?? editor.selectedUTF16Range
            commandTask?.cancel()
            commandTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let session = try await self.readySession(for: document.id)
                    guard self.isCurrent(document), let token = self.sessionToken else { return }
                    try await self.perform(command, session: session, token: token, document: document,
                                           editor: editor, selection: selection)
                } catch is CancellationError {
                    return
                } catch {
                    guard self.isCurrent(document) else { return }
                    switch command {
                    case .findReferences:
                        self.controller?.setItems([], for: .references, emptyMessage: LanguageIssue.message(error))
                    case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes:
                        self.controller?.setHierarchy([], title: "", emptyMessage: LanguageIssue.message(error))
                    default:
                        break
                    }
                    self.report(error)
                }
            }
        }
    }

    func peekDefinition(in editor: EditorViewController, offset: Int) {
        guard canReview(), let document = editor.reviewDocument, let source = editor.view.window else { return }
        let anchor = editor.caretScreenRect(at: offset)
        peekTask?.cancel()
        peekDocumentID = document.id
        let serverWasReady = isReady(document.id)
        if serverWasReady, let route = openedRoutes[document.id] { recordActivity(for: route.key) }
        peekTask = Task { [weak self, weak editor, weak source] in
            guard let self, let editor, let source else { return }
            @MainActor
            func sourceIsCurrent() -> Bool {
                editor.view.window === source && self.isReviewSourceCurrent(editor, document)
            }

            guard sourceIsCurrent() else { return }
            var locations: [ReviewLocation] = []
            if !serverWasReady {
                locations = await Self.localDefinitions(in: editor, document: document, offset: offset)
            }
            guard sourceIsCurrent() else { return }
            if locations.isEmpty, serverWasReady || self.requestServer(for: document),
               let server = try? await self.readySession(for: document.id) {
                locations = (try? await server.definition(document: document, offset: offset))?
                    .compactMap { ReviewLocation($0) } ?? []
            }
            if serverWasReady, locations.isEmpty, sourceIsCurrent() {
                locations = await Self.localDefinitions(in: editor, document: document, offset: offset)
            }
            guard sourceIsCurrent(), NSApp.keyWindow == nil || NSApp.keyWindow === source else { return }
            if locations.isEmpty {
                editor.showHover(L10n.text("No definition found."), atUTF16Offset: offset)
            } else {
                self.showReview(.source(locations, selected: 0, anchor: anchor), editor.view)
            }
        }
    }

    private func isReviewSourceCurrent(_ editor: EditorViewController, _ original: Document) -> Bool {
        guard !Task.isCancelled, pluginHost?.isValid != false, canReview(), let current = editor.reviewDocument else { return false }
        return current.id == original.id && current.revision == original.revision
            && current.fileURL == original.fileURL && current.language == original.language
    }

    private static func localDefinitions(in editor: EditorViewController, document: Document,
                                         offset: Int) async -> [ReviewLocation] {
        let text = document.content as NSString
        guard (0...text.length).contains(offset), text.length > 0,
              let identifier = try? NSRegularExpression(pattern: #"[$_\p{L}][$_\p{L}\p{M}\p{N}]*"#) else { return [] }
        let line = text.lineRange(for: NSRange(location: offset, length: 0))
        guard let match = identifier.matches(in: document.content, range: line).first(where: {
            NSLocationInRange(offset, $0.range) || NSMaxRange($0.range) == offset
        }) else { return [] }
        let name = text.substring(with: match.range)
        let firstLine = editor.reviewFirstLine
        let symbols = await editor.localDocumentSymbols(for: document).filter { $0.name == name }
        let map = TextCoordinateMap(lspText: document.content)
        return symbols.sorted { abs($0.range.location - offset) < abs($1.range.location - offset) }.compactMap { symbol in
            guard let start = map.exactPosition(atUTF16Offset: symbol.range.location),
                  let end = map.exactPosition(atUTF16Offset: NSMaxRange(symbol.range)) else { return nil }
            return ReviewLocation(documentID: document.id, url: document.fileURL, range: NavigationRange(
                start: .init(line: start.line + firstLine - 1, character: start.utf16Column),
                end: .init(line: end.line + firstLine - 1, character: end.utf16Column)), subtitle: symbol.name)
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
            guard let (action, preview) = chooseCodeAction(actions, offset: offset, previewOnly: false) else { return }
            guard isCurrent(document, token: token) else { return }
            if preview {
                previewCodeAction(action, applier: applier, snapshot: snapshot, session: session,
                                  document: document, source: editor.view)
                return
            }
            let resolved = try await resolveCodeAction(action, for: document, session: session)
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
            if let command = resolved.command { try await session.execute(command, document: document) }
        default:
            break
        }
    }

    func previewDiagnostic(_ location: DocumentLocation, from source: NSView) {
        guard canReview(), let context,
              let document = context.documents.documents.first(where: { $0.fileURL.map(FileDocumentURI.encode) == location.uri }),
              let editor, let selection = location.range.utf16Range(in: document.content),
              requestServer(for: document) else { return }
        commandTask?.cancel()
        commandTask = Task { [weak self, weak source] in
            guard let self else { return }
            do {
                let server = try await self.readySession(for: document.id)
                let applier = WorkspaceEditApplier(documents: context.documents, editor: editor)
                let snapshot = applier.snapshot()
                let actions = try await server.codeActions(document: document, range: location.range,
                                                           diagnostics: self.diagnosticsAt(selection, in: document))
                guard !Task.isCancelled, self.canReview(), let source, source.window === self.window,
                      self.context?.documents.document(id: document.id)?.revision == document.revision,
                      let (action, _) = self.chooseCodeAction(actions, offset: selection.location, previewOnly: true) else { return }
                self.previewCodeAction(action, applier: applier, snapshot: snapshot, session: server, document: document, source: source)
            } catch {
                if !Task.isCancelled { self.report(error) }
            }
        }
    }

    private func resolveCodeAction(_ action: LSPCodeAction, for document: Document,
                                   session: LanguageServerManager) async throws -> LSPCodeAction {
        if action.edit == nil, action.data != nil { return try await session.resolve(action, document: document) }
        return action
    }

    private func previewCodeAction(_ action: LSPCodeAction, applier: WorkspaceEditApplier,
                                   snapshot: WorkspaceEditApplier.Snapshot, session: LanguageServerManager,
                                   document: Document, source: NSView) {
        let root = context?.workspace.rootURL
        let key = openedRoutes[document.id]?.key
        let token = key.flatMap { sessionTokens[$0] }
        let isCurrent = { [weak self] in
            guard let self, self.canReview(), self.pluginHost?.isValid != false,
                  let context = self.context, context.workspace.rootURL == root,
                  let current = context.documents.document(id: document.id),
                  current.revision == document.revision, current.fileURL == document.fileURL,
                  key.flatMap({ self.sessionTokens[$0] }) == token else { return false }
            return true
        }
        showReview(.diff(title: L10n.text("Preview Changes…"), subtitle: action.title) { [weak self] in
            guard let self, isCurrent() else { throw CancellationError() }
            let resolved = try await self.resolveCodeAction(action, for: document, session: session)
            if let reason = resolved.disabled?.reason { throw Failure(message: reason) }
            guard let edit = resolved.edit else {
                throw Failure(message: L10n.text("This code action has no text changes to preview."))
            }
            return try await applier.preview(edit, to: snapshot, actionName: resolved.title, isCurrent: isCurrent) { [weak self] urls in
                guard let self else { return }
                await self.notifyDiskChanges(urls, session: session)
                if let command = resolved.command {
                    do { try await session.execute(command, document: document) }
                    catch { self.reportBackground(error) }
                }
            }
        }, source)
    }

    private func diagnosticsAt(_ selection: NSRange, in document: Document) -> [LSPDiagnostic] {
        guard let url = document.fileURL, let values = diagnostics[LSPFileURI.encode(url)], !values.isEmpty else { return [] }
        let coordinates = TextCoordinateMap(lspText: document.content)
        return values.filter { diagnostic in
            guard let range = diagnostic.range.utf16Range(using: coordinates) else { return false }
            return range.location <= NSMaxRange(selection) && selection.location <= NSMaxRange(range)
        }
    }

    private func applyServerEdit(_ edit: LSPWorkspaceEdit, from key: LanguageServerSessionKey, token: UUID) async -> LSPApplyEditResult {
        guard sessionTokens[key] == token, let session, let context, let editor else {
            return LSPApplyEditResult(applied: false, failureReason: L10n.text("The language server workspace has changed."))
        }
        let applier = WorkspaceEditApplier(documents: context.documents, editor: editor)
        do {
            let changed = try await applier.apply(edit, to: applier.snapshot(), actionName: L10n.text("Code Action")) {
                self.pluginHost?.isValid != false && self.sessionTokens[key] == token
            }
            await notifyDiskChanges(changed, session: session)
            return LSPApplyEditResult(applied: true)
        } catch {
            return LSPApplyEditResult(applied: false, failureReason: LanguageIssue.message(error))
        }
    }

    private func notifyDiskChanges(_ urls: [URL], session: LanguageServerManager) async {
        guard !urls.isEmpty else { return }
        do { try await session.didChangeFiles(urls) }
        catch { reportBackground(error) }
    }

    private func outlineItem(_ symbol: LSPDocumentSymbol, uri: String) -> OutlineViewController.Item {
        .init(symbol.name, detail: symbol.detail, icon: documentSymbolIcon(symbol.kind),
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
                        return try await session.incomingCalls(item: item, document: document).map(\.from)
                    }
                    return try await session.outgoingCalls(item: item, document: document).map(\.to)
                }
            }
        default:
            let roots = try await session.prepareTypeHierarchy(document: document, offset: offset)
            items = roots.map { item in
                hierarchyItem(item, token: token) { session, item in
                    if command == .showSupertypes { return try await session.supertypes(item: item, document: document) }
                    return try await session.subtypes(item: item, document: document)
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
                     icon: documentSymbolIcon(symbol.kind), location: location) { [weak self] in
            guard let self, self.ready, self.sessionToken == token, let session = self.session else {
                throw Failure(message: L10n.text("Run the hierarchy command again to refresh these results."))
            }
            await self.syncTask?.value
            try Task.checkCancellation()
            if let key = self.activeRoute?.key { self.recordActivity(for: key) }
            let items = try await loadRelated(session, symbol)
            guard self.sessionToken == token else { throw CancellationError() }
            return items.map {
                self.hierarchyItem($0, token: token, ancestors: ancestors + [location], loadRelated: loadRelated)
            }
        }
    }

    private func showWorkspaceSymbols(intent: FloatingPickerCoordinator.Intent?) {
        guard let document = context?.documents.activeDocument, requestServer(for: document) else { return }
        _ = presentPicker(.symbols { [weak self] query in
            guard let self, self.isCurrent(document), self.requestServer(for: document) else { throw CancellationError() }
            let server = try await self.readySession(for: document.id)
            let token = self.sessionToken
            let symbols = try await server.workspaceSymbols(query: query, document: document)
            guard self.isCurrent(document, token: token) else { throw CancellationError() }
            return symbols.map { symbol in
                QuickOpenPanel.Result(title: symbol.name, detail: self.fileLabel(symbol.location.uri),
                                      icon: .init(symbol: documentSymbolIcon(symbol.kind)),
                                      open: { [weak self] in self?.navigate(symbol.location) })
            }
        }, command: .workspaceSymbols, intent: intent)
    }

    private func showDocumentSymbolPicker(intent: FloatingPickerCoordinator.Intent?) {
        guard isEditorVisible(), let document = context?.documents.activeDocument, let editor,
              let panel = presentPicker(.documentSymbols, command: .documentSymbolPicker, intent: intent) else { return }
        pickerTask = Task { [weak self, weak panel, weak editor] in
            guard let self, let panel, let editor else { return }
            let coordinates = TextCoordinateMap(lspText: document.content)
            if self.ready, let key = self.activeRoute?.key { self.recordActivity(for: key) }
            if let symbols = self.documentSymbols(for: document) {
                panel.setLocalResults(self.symbolResults(symbols, for: document, coordinates: coordinates))
                return
            }
            let server = self.ready ? self.session : nil
            let token = self.sessionToken
            let sync = self.syncTask
            async let remote = Self.requestDocumentSymbols(server, sync: sync, document: document)
            let local = await QuickOpenPanel.localDocumentSymbolResults(for: document, in: editor) { [weak self] range in
                guard let self, self.isCurrent(document) else { return }
                self.navigateInDocument(document.id, range)
            }
            guard self.isCurrent(document), self.picker === panel else { return }
            panel.setLocalResults(local)
            if let symbols = await remote, self.isCurrent(document, token: token), self.picker === panel {
                panel.setLocalResults(self.symbolResults(symbols, for: document, coordinates: coordinates))
            }
        }
    }

    private nonisolated static func requestDocumentSymbols(_ server: LanguageServerManager?, sync: Task<Void, Never>?,
                                                          document: Document) async -> [LSPDocumentSymbol]? {
        guard let server, await server.capabilities(for: document)?.supports(.documentSymbol) == true else { return nil }
        await sync?.value
        return try? await server.documentSymbols(document: document)
    }

    private func symbolResults(_ symbols: [LSPDocumentSymbol], for document: Document,
                               coordinates: TextCoordinateMap) -> [QuickOpenPanel.Result] {
        var results: [QuickOpenPanel.Result] = []
        func append(_ symbols: [LSPDocumentSymbol]) {
            for symbol in symbols {
                if let range = symbol.selectionRange.utf16Range(using: coordinates) {
                    results.append(symbolResult(name: symbol.name, icon: documentSymbolIcon(symbol.kind),
                                                line: symbol.selectionRange.start.line + 1,
                                                range: range, document: document))
                }
                append(symbol.children ?? [])
            }
        }
        append(symbols)
        return results
    }

    private func symbolResult(name: String, icon: String, line: Int, range: NSRange,
                              document: Document) -> QuickOpenPanel.Result {
        .init(title: name, detail: L10n.format("Line %ld", line), icon: .init(symbol: icon)) { [weak self] in
            guard let self, self.isCurrent(document) else { return }
            self.navigateInDocument(document.id, range)
        }
    }

    private func presentPicker(_ source: QuickOpenPanel.Source, command: CommandID,
                               intent requested: FloatingPickerCoordinator.Intent?) -> QuickOpenPanel? {
        guard let window, let intent = requested ?? floatingPickers.begin(in: window),
              floatingPickers.isCurrent(intent, in: window) else { return nil }
        if pickerCommand == command, picker?.isVisible == true {
            dismissPicker()
            return nil
        }
        dismissSignatureHelp()
        let panel = QuickOpenPanel(relativeTo: window, source: source)
        let completionEditor = command == .completeCode ? editor : nil
        panel.onDismiss = { [weak self, weak panel, weak completionEditor] _ in
            completionEditor?.setInlinePredictionCompletionVisible(false)
            guard let self, self.picker === panel else { return }
            self.pickerTask?.cancel()
            self.pickerTask = nil
            self.picker = nil
            self.pickerCommand = nil
        }
        panel.surfaceMode = settings.glassSurfaceMode
        guard floatingPickers.present(panel, in: window, intent: intent) else { return nil }
        picker = panel
        pickerCommand = command
        completionEditor?.setInlinePredictionCompletionVisible(true)
        return panel
    }

    private func showCompletions(intent: FloatingPickerCoordinator.Intent?) {
        guard isEditorVisible(), let editor, let document = context?.documents.activeDocument,
              requestServer(for: document) else { return }
        let selection = editor.selectedUTF16Range
        guard let panel = presentPicker(.completions, command: .completeCode, intent: intent) else { return }
        pickerTask = Task { [weak self, weak panel] in
            guard let self, let panel else { return }
            do {
                let server = try await self.readySession(for: document.id)
                let items = try await server.completion(document: document, offset: selection.location)
                guard self.isCurrent(document), self.picker === panel else { return }
                panel.setLocalResults(items.filter { $0.insertTextFormat != 2 }.map { item in
                    .init(title: item.label, detail: item.detail ?? "", icon: .init(symbol: "text.cursor")) { [weak self] in
                        self?.insertCompletion(item, in: document, selection: selection)
                    }
                })
            } catch {
                guard self.isCurrent(document), self.picker === panel else { return }
                panel.setLocalResults([])
                self.reportBackground(error)
            }
        }
    }

    private func insertCompletion(_ item: LSPCompletionItem, in document: Document, selection: NSRange) {
        guard isCurrent(document), let editor else { return }
        let fallback = selection.length == 0 ? Self.completionPrefix(in: document.content, at: selection.location) : selection
        let primary: LSPTextEdit
        if let textEdit = item.textEdit, let range = textEdit.insertionRange {
            primary = .init(range: range, newText: textEdit.newText)
        } else {
            guard let range = LSPRange(utf16Range: fallback, in: document.content) else { return }
            primary = .init(range: range, newText: item.insertText ?? item.label)
        }
        do {
            let edits = try LSPTextEditApplier.resolve(textEdits: [primary] + (item.additionalTextEdits ?? []), in: document.content)
            if editor.applyTextEdits(edits.map { .init(range: $0.range, newText: $0.newText) },
                                     to: document.id, revision: document.revision, actionName: L10n.text("Insert Completion")) {
                editor.focus()
            }
        } catch {
            reportBackground(error)
        }
    }

    private static func completionPrefix(in content: String, at offset: Int) -> NSRange {
        let text = content as NSString
        var start = offset
        while start > 0 {
            let range = text.rangeOfComposedCharacterSequence(at: start - 1)
            guard NSMaxRange(range) == start,
                  text.substring(with: range).unicodeScalars.allSatisfy({
                      $0 == "_" || CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                  }) else { break }
            start = range.location
        }
        return NSRange(location: start, length: offset - start)
    }

    package func typedLanguageCharacter(_ character: String) {
        if character == ")" { dismissSignatureHelp() }
        else { requestSignatureHelp(trigger: character) }
    }

    package func signatureCursorMoved() {
        guard let call = signatureCall, let document = context?.documents.activeDocument, let editor else { return }
        let offset = editor.selectedUTF16Range.location
        guard call.documentID == document.id,
              call.opener.map({ $0 == SignatureCallScope.opener(in: document.content, before: offset) }) ?? (call.offset == offset)
        else { dismissSignatureHelp(); return }
        guard call.offset != offset else { return }
        signatureCall?.offset = offset
        if let help = signatureContext, let window {
            signatureHUD?.show(help, in: window, tracking: editor, at: offset)
        }
    }

    @discardableResult
    package func dismissSignatureHelp() -> Bool {
        let hadHelp = signatureHUD?.isVisible == true || signatureTask != nil
        signatureTask?.cancel()
        signatureTask = nil
        signatureCall = nil
        signatureContext = nil
        signatureHUD?.dismiss()
        signatureHUD = nil
        return hadHelp
    }

    package func requestSignatureHelp(trigger: String? = nil) {
        guard isEditorVisible(), let document = context?.documents.activeDocument, let editor,
              trigger.map({ ready && signatureTriggers.contains($0) }) ?? true,
              requestServer(for: document) else { return }
        let offset = editor.selectedUTF16Range.location
        let opener = SignatureCallScope.opener(in: document.content, before: offset)
        let previous = signatureCall?.documentID == document.id && signatureCall?.opener == opener ? signatureContext : nil
        signatureTask?.cancel()
        signatureCall = (document.id, opener, offset)
        signatureTask = Task { [weak self, weak editor] in
            guard let self, let editor else { return }
            defer { if !Task.isCancelled { self.signatureTask = nil } }
            do {
                let server = try await self.readySession(for: document.id)
                let caps = await server.capabilities(for: document)
                guard !Task.isCancelled else { return }
                guard caps?.supports(.signatureHelp) == true else {
                    self.dismissSignatureHelp()
                    return
                }
                let help = try await server.signatureHelp(document: document, offset: offset, triggerCharacter: trigger,
                                                          retrigger: previous != nil, activeSignatureHelp: previous)
                guard !Task.isCancelled, self.isCurrent(document), editor === self.editor,
                      editor.selectedUTF16Range.location == offset else { return }
                guard let help, let window = self.window else { self.dismissSignatureHelp(); return }
                let hud = self.signatureHUD ?? SignatureHelpPanel()
                hud.surfaceMode = self.settings.glassSurfaceMode
                guard hud.show(help, in: window, tracking: editor, at: offset) else { self.dismissSignatureHelp(); return }
                self.signatureHUD = hud
                self.signatureContext = help
            } catch {
                guard !Task.isCancelled, self.isCurrent(document) else { return }
                self.dismissSignatureHelp()
                if trigger == nil { self.reportBackground(error) }
            }
        }
    }

    private func chooseCodeAction(_ actions: [LSPCodeAction], offset: Int, previewOnly: Bool) -> (LSPCodeAction, Bool)? {
        guard let window else { return nil }
        if actions.isEmpty {
            if previewOnly { report(Failure(message: L10n.text("No code actions available."))) }
            else { editor?.showHover(L10n.text("No code actions available."), atUTF16Offset: offset) }
            return nil
        }
        let menu = NSMenu(title: L10n.text("Code Actions"))
        menu.autoenablesItems = false
        var chosen: (LSPCodeAction, Bool)?
        for action in actions {
            let canPreview = action.disabled == nil && (action.edit != nil || action.data != nil)
            if canReview(), !previewOnly {
                let group = NSMenuItem(title: action.title, action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                let apply = WorkspaceMenuItem(title: L10n.text("Apply")) { chosen = (action, false) }
                apply.isEnabled = action.disabled == nil
                let preview = WorkspaceMenuItem(title: L10n.text("Preview Changes…")) { chosen = (action, true) }
                preview.isEnabled = canPreview
                preview.toolTip = action.disabled?.reason ?? (canPreview ? nil : L10n.text("This code action has no text changes to preview."))
                submenu.addItem(apply)
                submenu.addItem(preview)
                group.submenu = submenu
                menu.addItem(group)
            } else {
                let item = WorkspaceMenuItem(title: action.title) { chosen = (action, previewOnly) }
                item.isEnabled = previewOnly ? canPreview : action.disabled == nil
                item.toolTip = action.disabled?.reason
                menu.addItem(item)
            }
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
        let value = configuration(for: .go)?.executablePath ?? ""
        Task { [weak self] in
            guard let self, let path = await self.prompt(title: L10n.text("Configure gopls Path"), button: L10n.text("Save"),
                                                         placeholder: L10n.text("Discover automatically"), value: value) else { return }
            guard self.context != nil else { return }
            if var configuration = self.settings.languageServerConfigurations[.go] {
                configuration.executablePath = path.isEmpty ? nil : path
                self.settings.languageServerConfigurations[.go] = configuration
            } else {
                self.settings.goplsPath = path
            }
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

    private func report(_ error: Error) {
        guard let window, window.attachedSheet == nil else { return }
        LanguageIssue.alert(error).beginSheetModal(for: window)
    }

    private func reportBackground(_ error: Error, serverID: String? = nil) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        log(L10n.format("LSP · %@ · %@", serverID ?? activeRoute?.key.serverID ?? "LSP", LanguageIssue.message(error)))
    }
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
