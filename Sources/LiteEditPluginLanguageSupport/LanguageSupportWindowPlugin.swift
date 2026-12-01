import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
package final class LanguageSupportWindowPlugin: LanguageSupportPlugin {
    package let id = ModuleID.languageSupport.rawValue
    private weak var window: (any WorkspacePluginHost)?
    private weak var host: (any PluginHost)?
    private var module: LanguageSupportModule?
    private var formattingTask: Task<Void, Never>?

    private init(window: (any WorkspacePluginHost)?) { self.window = window }

    package static func descriptor(for window: any WorkspacePluginHost, includesReview: Bool) -> PluginDescriptor {
        PluginDescriptor(id: ModuleID.languageSupport.rawValue, title: "Language Support",
                         summary: "Navigate symbols, format code, and connect to language servers.",
                         keywords: ["LSP", L10n.text("Document Outline")],
                         menuCommands: LanguageSupportModule.allActions.map(\.descriptor)
                            .filter { includesReview || $0.id != .peekDefinition },
                         triggers: [.pane(.inspector(LanguageSupportModule.panelID))],
                         commandAvailability: { [weak window] command in
            guard let window else { return false }
            return Self.canRun(command, in: window)
        }, commandDispatch: { [weak window] in
            window?.runLanguageCommand($0, offset: nil)
        }, commandsAvailableWhenDisabled: [.formatDocument, .documentSymbolPicker]) { [weak window] in
            LanguageSupportWindowPlugin(window: window)
        }
    }

    package static func shouldActivate(for document: Document, settings: ModuleSettingsStore) -> Bool {
        let language = LanguageServerManager.effectiveLanguage(for: document)
        return LanguageServerManager.supports(document, configuration: settings.languageServerConfigurations[language])
    }

    package static func serverName(for document: Document, settings: ModuleSettingsStore) -> String? {
        let language = LanguageServerManager.effectiveLanguage(for: document)
        let configuration = settings.languageServerConfigurations[language]
        guard LanguageServerManager.supports(document, configuration: configuration) else { return nil }
        let legacyPath = language == .go && configuration == nil ? settings.goplsPath : nil
        if let path = (configuration?.executablePath ?? legacyPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        let presets = LanguageServerPreset.presets(for: language)
        return (presets.first { $0.rawValue == configuration?.presetID } ?? presets.first)?.rawValue
    }

    package static func canRun(_ command: CommandID, in window: any WorkspacePluginHost) -> Bool {
        guard !window.isClosing else { return false }
        if command == .formatDocument { return canFormatCurrentDocument(in: window) }
        if command == .documentSymbolPicker {
            return window.documents.activeDocument != nil && !window.showingDiff && !window.showsMediaPreview
        }
        guard window.settings.isEnabled(.languageSupport) else { return false }
        if command == .peekDefinition {
            return window.canShowReviewWindow && !window.showingDiff && !window.showsMediaPreview
                && window.activeEditor.presentedDocumentID != nil
        }
        if !command.requiresLanguageServer { return true }
        guard window.settings.lspStartupMode != .disabled, !window.showingDiff, !window.showsMediaPreview,
              window.window?.attachedSheet == nil, let document = window.documents.activeDocument,
              shouldActivate(for: document, settings: window.settings) else { return false }
        switch command {
        case .startLanguageServer: return !window.canStopLanguageServer
        case .stopLanguageServer, .restartLanguageServer: return window.canStopLanguageServer
        default: return true
        }
    }

    package static func canFormatCurrentDocument(in window: any WorkspacePluginHost) -> Bool {
        guard !window.isClosing, window.canSaveCurrentDocument, window.window?.attachedSheet == nil,
              let document = window.documents.activeDocument else { return false }
        return canFormat(document, in: window)
    }

    private static func canFormat(_ document: Document, in window: any WorkspacePluginHost) -> Bool {
        guard document.allowsLanguageAutomation else { return false }
        return !ExternalFormatterService.tools(for: document.language).isEmpty ||
            (window.settings.isEnabled(.languageSupport) && window.settings.lspStartupMode != .disabled &&
             (window.settings.lspStartupMode == .automatic || window.canStopLanguageServer) &&
             shouldActivate(for: document, settings: window.settings))
    }

    package static func canFormatReviewDocument(in editor: EditorViewController, workspace: any WorkspacePluginHost) -> Bool {
        guard !workspace.isClosing, editor.acceptsEditorCommands, let document = editor.reviewDocument else { return false }
        return canFormat(document, in: workspace)
    }

    package static func formatReviewDocument(in editor: EditorViewController, workspace: any WorkspacePluginHost) {
        formatReviewDocument(in: editor, workspace: workspace, module: nil)
    }

    package func formatReviewDocument(in editor: EditorViewController) {
        guard let window, host?.isValid == true else { return }
        Self.formatReviewDocument(in: editor, workspace: window, module: module)
    }

    private static func formatReviewDocument(in editor: EditorViewController, workspace: any WorkspacePluginHost,
                                              module: LanguageSupportModule?) {
        guard canFormatReviewDocument(in: editor, workspace: workspace), let document = editor.reviewDocument else { return }
        let provider = module?.formattingProvider(for: document, allowsBackground: true)
        _ = applyFormatting(document, with: editor, in: workspace, provider: provider)
    }

    package static func formatCurrentDocument(in window: any WorkspacePluginHost) -> Task<Void, Never>? {
        formatCurrentDocument(in: window, module: nil)
    }

    package func activate(in host: any PluginHost) async throws {
        guard let window, !window.isClosing else { throw CancellationError() }
        self.host = host
        let module = LanguageSupportModule(
            editor: { [weak window] in window?.activeEditor }, window: window.window, settings: window.settings,
            isEditorVisible: { [weak window] in window?.showingDiff == false && window?.showsMediaPreview == false },
            navigate: { [weak window] in window?.openLanguageLocation($0) },
            navigateInDocument: { [weak window] id, range in
                guard let window, !window.showingDiff, !window.showsMediaPreview,
                      window.documents.activeDocumentID == id else { return }
                let origin = window.displayedLocation
                if window.activeEditor.selectUTF16Range(range) { window.recordJump(from: origin) }
            },
            revealPanel: { [weak self] in self?.showLanguagePanel() },
            isPanelVisible: { [weak window] in
                window?.isInspectorVisible == true && window?.inspectorSection == .navigation
            },
            isSymbolInspectorVisible: { [weak window] in
                window?.isInspectorVisible == true && window?.inspectorSection == .quickHelp
            },
            updateSymbol: { [weak window] in window?.updateInspectorSymbol($0) },
            updateDocumentSymbols: { [weak window] document, symbols in
                guard let window, !window.showingDiff else { return }
                let breadcrumbs = window.focusedPane.breadcrumbs
                if let document {
                    breadcrumbs.updateSymbols(symbols, for: document, offset: window.activeEditor.selectedUTF16Range.location)
                } else {
                    breadcrumbs.clearSymbols()
                }
            },
            updateDiagnostics: { [weak window] status, rows, errors, warnings in
                window?.updateLanguageServer(status, rows: rows, errors: errors, warnings: warnings)
            },
            floatingPickers: window.floatingPickers,
            log: { [weak window] in window?.logActivity($0) },
            canReview: { [weak window] in window?.canShowReviewWindow == true },
            showReview: { [weak window] request, source in window?.showReview(request, from: source) }
        )
        self.module = module
        module.activate(in: host)
        window.drawerDiagnosticMenu = { [weak window, weak module] diagnostic, source in
            guard let window, window.canShowReviewWindow,
                  let target = ReviewLocation(diagnostic.location, subtitle: diagnostic.message) else { return nil }
            let menu = NSMenu()
            menu.addItem(WorkspaceMenuItem(title: L10n.text("Peek in Review Window")) { [weak window, weak source] in
                window?.showReview(.source([target], selected: 0), from: source)
            })
            if window.documents.documents.contains(where: { $0.fileURL.map(FileDocumentURI.encode) == diagnostic.location.uri }) {
                menu.addItem(WorkspaceMenuItem(title: L10n.text("Preview Changes…")) { [weak module, weak source] in
                    if let source { module?.previewDiagnostic(diagnostic.location, from: source) }
                })
            }
            return menu
        }
        host.onTeardown { [weak self, weak window, weak module] in
            self?.formattingTask?.cancel()
            module?.deactivate()
            guard let window else { return }
            window.drawerDiagnosticMenu = nil
            window.updateInspectorSymbol(nil)
            for pane in window.panes.values { pane.breadcrumbs.clearSymbols() }
        }
        host.registerView(in: .inspector(LanguageSupportModule.panelID)) { [weak module] in module?.outlineController }
        guard host.isValid else { throw CancellationError() }
        for pane in window.panes.values { configureDefinitionClick(for: pane) }
    }

    package func deactivate() async {
        let module = self.module
        self.module = nil
        module?.deactivate()
        await module?.waitForShutdown()
    }

    package var canStopLanguageServer: Bool { module?.canStopLanguageServer == true }
    package var hasRunningLanguageServers: Bool { module?.hasRunningLanguageServers == true }
    package var activeLanguageServerStatus: String? { module?.activeLanguageServerStatus }

    package func shutdownIdleServers() { module?.shutdownIdleServers() }

    package func hoverIfReady(_ request: EditorHoverRequest) async -> EditorHoverInfo? {
        guard host?.isValid == true else { return nil }
        return await module?.hoverIfReady(request)
    }

    package func run(_ command: CommandID, offset: Int?, pickerIntent: FloatingPickerCoordinator.Intent? = nil) {
        guard host?.isValid == true else { return }
        if command == .formatDocument { _ = formatCurrentDocument() }
        else if command == .peekDefinition, let editor = window?.activeEditor {
            peekDefinition(in: editor, offset: offset ?? editor.navigationOffset)
        }
        else { module?.run(command, offset: offset, pickerIntent: pickerIntent) }
    }

    package func peekDefinition(in editor: EditorViewController, offset: Int) {
        guard host?.isValid == true, window?.canShowReviewWindow == true else { return }
        module?.peekDefinition(in: editor, offset: offset)
    }

    package func formatCurrentDocument() -> Task<Void, Never>? {
        guard let window, host?.isValid == true else { return nil }
        let task = Self.formatCurrentDocument(in: window, module: module)
        formattingTask = task
        return task
    }

    private static func formatCurrentDocument(in window: any WorkspacePluginHost,
                                              module: LanguageSupportModule?) -> Task<Void, Never>? {
        guard canFormatCurrentDocument(in: window) else { return nil }
        let editor = window.activeEditor
        editor.finishMarkedText()
        guard let document = window.documents.activeDocument else { return nil }
        let provider = module?.formattingProvider(for: document)
        return applyFormatting(document, with: editor, in: window, provider: provider)
    }

    private static func applyFormatting(_ document: Document, with editor: EditorViewController,
                                        in window: any WorkspacePluginHost,
                                        provider: DocumentFormatter.ServerProvider?) -> Task<Void, Never> {
        let overrides = window.settings.formatterOverrides
        let root = window.workspace.rootURL
        return window.applyFormatting(to: document, in: editor, named: "Format Document") {
            try await DocumentFormatter().edits(for: document, workspace: root,
                                                overrides: overrides, serverProvider: provider)
        }
    }

    package func configureDefinitionClick(for pane: EditorPaneViewController) {
        let id = pane.id
        pane.editor.onDefinitionClick = { [weak self] offset in
            guard let self, self.host?.isValid == true, let window = self.window,
                  window.settings.isEnabled(.languageSupport), window.settings.lspStartupMode != .disabled,
                  let documentID = window.editorLayout.activeDocumentID(in: id),
                  let document = window.documents.document(id: documentID),
                  Self.shouldActivate(for: document, settings: window.settings) else { return false }
            window.focusPane(id, moveResponder: true)
            self.run(.goToDefinition, offset: offset)
            return true
        }
        pane.editor.onTypeLanguageCharacter = { [weak self] character in
            guard let self, self.host?.isValid == true, self.window?.editorLayout.focusedPaneID == id else { return }
            self.module?.typedLanguageCharacter(character)
        }
        pane.editor.onCancelLanguageHelp = { [weak self] in
            self?.host?.isValid == true && self?.module?.dismissSignatureHelp() == true
        }
        pane.editor.onResignEditorFocus = { [weak self] in
            guard let self, self.host?.isValid == true, self.window?.editorLayout.focusedPaneID == id else { return }
            self.module?.dismissSignatureHelp()
        }
    }

    package func refreshInspector() {
        module?.refreshSymbolInspection()
        guard let window, window.isInspectorVisible, window.inspectorSection == .navigation else { return }
        module?.refreshOutline()
    }

    package func documentSymbols(for document: Document) -> [DocumentSymbol]? { module?.documentSymbols(for: document) }

    package func cursorMoved() {
        module?.signatureCursorMoved()
        module?.refreshSymbolInspection()
    }

    package func dismissPicker() { module?.dismissPicker() }

    package func updatePickerSurface() { module?.updatePickerSurface() }

    private func showLanguagePanel() {
        window?.showInspectorOutline()
    }
}
