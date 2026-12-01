import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    var explorer: (any ExplorerPlugin)? { modules.activePlugin(id: ModuleID.explorer.rawValue) as? any ExplorerPlugin }
    var shellPlugin: (any ShellPlugin)? { modules.activePlugin(id: ModuleID.shell.rawValue) as? any ShellPlugin }
    var sourceControl: (any SourceControlPlugin)? { modules.activePlugin(id: ModuleID.sourceControl.rawValue) as? any SourceControlPlugin }
    var languageSupport: (any LanguageSupportPlugin)? { modules.activePlugin(id: ModuleID.languageSupport.rawValue) as? any LanguageSupportPlugin }
    var canStopLanguageServer: Bool { languageSupport?.canStopLanguageServer == true }
    var mediaPreview: (any MediaPreviewPlugin)? { modules.activePlugin(id: ModuleID.mediaPreview.rawValue) as? any MediaPreviewPlugin }

    var gitBranchPicker: QuickOpenPanel? { sourceControl?.gitBranchPicker }
    var canInspectInlineBlame: Bool { sourceControl?.canInspectInlineBlame == true }
    var canToggleGitBlame: Bool {
        modules.isEnabled(id: ModuleID.sourceControl.rawValue) && !showingDiff && documents.activeDocument?.fileURL != nil
    }
    var editorHasFocus: Bool {
        guard let firstResponder = window?.firstResponder as? NSView else { return false }
        return firstResponder.isDescendant(of: editorVC.view)
    }
    var showsGitBlame: Bool { sourceControl?.showsGitBlame == true }
    var canToggleMarkdownPreview: Bool {
        modules.isEnabled(id: ModuleID.mediaPreview.rawValue) && settings.isEnabled(.markdownPreview) &&
            !showingDiff && documents.activeDocument?.language == .markdown
    }
    var showsMarkdownPreview: Bool { !showingDiff && focusedPane.hasMarkdownPreview }
    var showsMediaPreview: Bool {
        guard !showingDiff, modules.isEnabled(id: ModuleID.mediaPreview.rawValue) else { return false }
        return focusedPane.mediaPreview != nil || documents.activeDocument?.isAssetPlaceholder == true
    }
    var canToggleSVGSource: Bool { mediaPreview?.canToggleSVGSource == true }
    var canToggleTableSource: Bool { mediaPreview?.canToggleTableSource == true }
    var isWatchingWorkspace: Bool { explorer?.isWatchingWorkspace == true }

    func installPlugins(_ descriptors: [PluginDescriptor]) {
        for descriptor in descriptors { installPlugin(descriptor) }
        for panel in SidebarPanel.allCases where modules.descriptor(for: panel.id.rawValue) != nil {
            var descriptor = panel.commandDescriptor
            descriptor.isEnabled = { [weak self] in self?.modules.isEnabled(id: panel.id.rawValue) == true }
            commands.register(descriptor) { [weak self] in
                self?.showSidebarPanel(panel)
            }
        }
        updateSidebarAvailability()
    }

    @discardableResult
    func installPlugin(_ descriptor: PluginDescriptor) -> Bool {
        guard modules.register(descriptor) else { return false }
        let pluginID = descriptor.id
        for var command in descriptor.menuCommands {
            let commandID = command.id
            let defaultEnabled = command.isEnabled
            command.isEnabled = { [weak self] in
                self?.isPluginCommandEnabled(commandID, plugin: pluginID, defaultEnabled: defaultEnabled) == true
            }
            commands.registerFallback(command) { [weak self] in self?.runPluginCommand(commandID, plugin: pluginID) }
        }
        return true
    }

    func isPluginCommandEnabled(_ id: CommandID, plugin: String,
                                defaultEnabled: (@MainActor () -> Bool)?) -> Bool {
        guard !isClosing, window?.attachedSheet == nil, let descriptor = modules.descriptor(for: plugin),
              modules.isEnabled(id: plugin) || descriptor.commandsAvailableWhenDisabled.contains(id) else { return false }
        return (descriptor.commandAvailability?(id) ?? true) && (defaultEnabled?() ?? true)
    }

    func runPluginCommand(_ id: CommandID, plugin: String) {
        if let dispatch = modules.descriptor(for: plugin)?.commandDispatch { dispatch(id) }
        else {
            requestPlugin(id: plugin) { [weak self] in self?.commands.executeRegistered(id) }
        }
    }

    @discardableResult
    func unloadIdlePlugins() -> [String] {
        var protected: Set<String> = []
        if isSidebarVisible { protected.insert(currentPanel.id.rawValue) }
        if reviewWindow?.hasOpenPanels == true { protected.insert(ModuleID.reviewWindow.rawValue) }
        if shellPlugin?.hasActiveWaitStreams == true { protected.insert(ModuleID.shell.rawValue) }
        if languageSupport?.hasRunningLanguageServers == true { protected.insert(ModuleID.languageSupport.rawValue) }
        if let mediaPreview {
            if panes.values.contains(where: { $0.mediaPreview != nil || $0.hasMarkdownPreview }) {
                protected.insert(ModuleID.mediaPreview.rawValue)
            } else {
                restoredMediaStates = mediaPreview.snapshot()
            }
        }
        return modules.deactivateIdlePlugins(keeping: protected)
    }

    func requestPlugin(_ module: ModuleID, then action: (() -> Void)? = nil) {
        requestPlugin(id: module.rawValue, then: action)
    }

    func requestPlugin(id: String, then action: (() -> Void)? = nil) {
        guard !isClosing, modules.isEnabled(id: id) else { return }
        if modules.isActive(id: id) { action?(); return }
        if action == nil, pluginActivationTasks[id] != nil { return }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if action == nil, !Task.isCancelled { self.pluginActivationTasks[id] = nil } }
            guard !Task.isCancelled else { return }
            do {
                try await self.modules.activate(id: id)
                guard !Task.isCancelled, !self.isClosing else { return }
                action?()
            } catch {
                if action != nil, !(error is CancellationError), self.modules.isEnabled(id: id),
                   let window = self.window, window.attachedSheet == nil {
                    LocalizedIssue.alert(error).beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
        if action == nil { pluginActivationTasks[id] = task }
    }

    func cancelPluginDemand() {
        for task in pluginActivationTasks.values { task.cancel() }
        pluginActivationTasks.removeAll()
    }

    func updateVisiblePlugins() {
        guard !delayingPluginDemand, !restoringLayout, !isClosing else { return }
        refreshLanguageServerBadge()
        if isSidebarVisible, workspace.rootURL != nil, requestedPanel == .explorer, explorer == nil {
            showSidebarPanel(.explorer)
        }
        if let document = documents.activeDocument, !showingDiff, !showsMediaPreview {
            if document.fileURL != nil && (settings.gitGutterBarsEnabled || settings.inlineBlameEnabled) {
                requestPlugin(.sourceControl)
            }
            if settings.lspStartupMode == .automatic,
               Builtins.supportsLanguageAutomation(document, settings: settings) {
                requestPlugin(.languageSupport)
            }
        }
        updateMediaPreviews()
    }

    func showSidebarPanel(_ panel: SidebarPanel) {
        guard modules.isEnabled(id: panel.id.rawValue) else { return }
        requestedPanel = panel
        revealSidebar()
        requestPlugin(id: panel.id.rawValue) { [weak self] in
            guard let self, self.requestedPanel == panel else { return }
            self.showRegisteredPanel(panel)
        }
    }

    func showRegisteredPanel(_ panel: SidebarPanel) {
        let controller = pluginViews.controller(in: .sidebar(panel.id), for: editorLayout)
            ?? panels.descriptors.first(where: { $0.id == panel.id })?.makeView() as? NSViewController
        guard let controller else { return }
        currentPanel = panel
        sidebarHost.show(panel, view: controller.view)
        (controller as? any PluginSidebarFocus)?.focusSidebar()
    }

    func updateSidebarAvailability() {
        for panel in SidebarPanel.allCases { sidebarHost.setEnabled(modules.isEnabled(id: panel.id.rawValue), for: panel) }
    }

    func deactivateSidebarModules() {
        cancelPluginDemand()
        modules.deactivateAll()
        sidebarHost.clear()
    }

    func showSourceControl() { showSidebarPanel(.sourceControl) }

    func runGitCommand(_ command: CommandID) {
        let pickerIntent = command == .gitSwitchBranch ? window.flatMap { floatingPickers.begin(in: $0) } : nil
        guard command != .gitSwitchBranch || pickerIntent != nil else { return }
        let showPanel = ![.gitSwitchBranch, .toggleInlineBlame, .inspectInlineBlame, .toggleGitBlame].contains(command)
        if showPanel, modules.isEnabled(id: ModuleID.sourceControl.rawValue) {
            requestedPanel = .sourceControl
            revealSidebar()
        }
        requestPlugin(.sourceControl) { [weak self] in
            guard let self else { return }
            if let pickerIntent {
                guard let window = self.window, self.floatingPickers.isCurrent(pickerIntent, in: window) else { return }
            }
            if showPanel, self.requestedPanel == .sourceControl { self.showRegisteredPanel(.sourceControl) }
            self.sourceControl?.run(command, pickerIntent: pickerIntent)
        }
    }

    func toggleGitBlame() { runGitCommand(.toggleGitBlame) }

    func openGutterDiff(in id: PaneID, line: Int) {
        let source = editorLayout.activeDocumentID(in: id).flatMap(documents.document(id:)).map(PluginDocumentRevision.init)
        requestPlugin(.sourceControl) { [weak self] in
            guard let self, let source, self.editorLayout.activeDocumentID(in: id) == source.documentID,
                  self.documents.document(id: source.documentID)?.revision == source.revision else { return }
            self.sourceControl?.openGutterDiff(in: id, line: line)
        }
    }

    func refreshInlineBlame(line: Int? = nil, force: Bool = false) {
        sourceControl?.refreshInlineBlame(line: line, force: force)
    }

    func runLanguageCommand(_ command: CommandID, offset: Int? = nil) {
        if command == .hoverDocumentation { showHoverDocumentation(at: offset); return }
        guard Builtins.canRunLanguageCommand(command, in: self) else { return }
        if command == .formatDocument { _ = formatCurrentDocument(); return }
        if command == .stopLanguageServer || command == .restartLanguageServer {
            languageSupport?.run(command, offset: nil, pickerIntent: nil)
            return
        }
        if command == .documentSymbolPicker, floatingPickers.dismissDocumentSymbolPicker() { return }
        let opensPicker = [.workspaceSymbols, .documentSymbolPicker, .completeCode].contains(command)
        let pickerIntent = opensPicker ? window.flatMap { floatingPickers.begin(in: $0) } : nil
        guard !opensPicker || pickerIntent != nil else { return }
        if command == .documentSymbolPicker, let window, let pickerIntent,
           languageSupport == nil || !modules.isEnabled(id: ModuleID.languageSupport.rawValue) {
            showLocalDocumentSymbolPicker(in: window, intent: pickerIntent)
            return
        }
        let source = documents.activeDocument.map(PluginDocumentRevision.init)
        let pane = editorLayout.focusedPaneID
        requestPlugin(.languageSupport) { [weak self] in
            guard let self, Builtins.canRunLanguageCommand(command, in: self) else { return }
            if let pickerIntent {
                guard let window = self.window, self.floatingPickers.isCurrent(pickerIntent, in: window) else { return }
            }
            if offset != nil || opensPicker || command.requiresLanguageServer || command == .peekDefinition || command == .showOutline {
                guard self.editorLayout.focusedPaneID == pane,
                      self.documents.activeDocument.map(PluginDocumentRevision.init) == source else { return }
            }
            self.languageSupport?.run(command, offset: offset, pickerIntent: pickerIntent)
        }
    }

    private func showLocalDocumentSymbolPicker(in window: NSWindow, intent: FloatingPickerCoordinator.Intent) {
        guard let document = documents.activeDocument else { return }
        let pane = editorLayout.focusedPaneID
        let editor = editorVC
        let panel = QuickOpenPanel(relativeTo: window, source: .documentSymbols)
        panel.surfaceMode = settings.glassSurfaceMode
        guard floatingPickers.present(panel, in: window, intent: intent) else { return }
        let isCurrent: () -> Bool = { [weak self] in
            guard let self, self.editorLayout.focusedPaneID == pane, !self.showingDiff, !self.showsMediaPreview,
                  let current = self.documents.activeDocument else { return false }
            return current.id == document.id && current.revision == document.revision
                && current.fileURL == document.fileURL && current.language == document.language
        }
        let task = Task { [weak self, weak panel, weak editor] in
            guard let editor else { return }
            let results = await QuickOpenPanel.localDocumentSymbolResults(for: document, in: editor) { [weak self, weak editor] range in
                guard let self, let editor, isCurrent() else { return }
                let origin = self.displayedLocation
                if editor.selectUTF16Range(range) { self.recordJump(from: origin) }
            }
            guard !Task.isCancelled, isCurrent() else { return }
            panel?.setLocalResults(results)
        }
        panel.onDismiss = { _ in task.cancel() }
    }

    @discardableResult
    func formatCurrentDocument() -> Task<Void, Never>? {
        guard Builtins.canRunLanguageCommand(.formatDocument, in: self) else { return nil }
        if let languageSupport { return languageSupport.formatCurrentDocument() }
        let id = ModuleID.languageSupport.rawValue
        guard settings.lspStartupMode == .automatic, modules.isEnabled(id: id), let document = documents.activeDocument,
              Builtins.supportsLanguageAutomation(document, settings: settings) else {
            return Builtins.formatCurrentDocument(in: self)
        }
        formatTask?.cancel()
        let task = Task { [weak self] in
            guard let self, let plugin = try? await self.modules.activate(id: id) as? any LanguageSupportPlugin,
                  !Task.isCancelled, self.documents.activeDocument.map(PluginDocumentRevision.init) == PluginDocumentRevision(document)
            else { return }
            await plugin.formatCurrentDocument()?.value
        }
        formatTask = task
        return task
    }

    func configureLanguageCallbacks(for pane: EditorPaneViewController) {
        if let languageSupport { languageSupport.configureDefinitionClick(for: pane); return }
        let paneID = pane.id
        pane.editor.onDefinitionClick = { [weak self] offset in
            guard let self, self.modules.isEnabled(id: ModuleID.languageSupport.rawValue),
                  self.settings.lspStartupMode != .disabled,
                  let id = self.editorLayout.activeDocumentID(in: paneID), let document = self.documents.document(id: id),
                  Builtins.supportsLanguageAutomation(document, settings: self.settings) else { return false }
            self.focusPane(paneID)
            self.runLanguageCommand(.goToDefinition, offset: offset)
            return true
        }
    }

    func updateLanguageServer(_ status: String?, rows: [BottomDrawerViewController.Diagnostic], errors: Int, warnings: Int) {
        let previous = statusBar.languageServerButton.title
        statusBar.updateLanguageServer(languageServerBadgeTitle, errors: errors, warnings: warnings,
                                       showsDiagnostics: status != nil)
        if let drawerVC { drawerVC.update(rows, errors: errors, warnings: warnings) }
        else { pendingDrawerDiagnostics = (rows, errors, warnings) }
        logLanguageServer(status, errors: errors, warnings: warnings)
        if previous != statusBar.languageServerButton.title { refreshCommands() }
    }

    func openLanguageLocation(_ location: DocumentLocation) {
        guard let url = FileDocumentURI.decode(location.uri) else { return }
        let origin = displayedLocation
        do {
            let canonical = FileDocumentURI.encode(url)
            let existing = documents.documents.first { $0.fileURL.map(FileDocumentURI.encode) == canonical }
            let document = try documents.openFile(url: existing?.fileURL ?? url, inNewTab: true)
            setDiffVisible(false)
            RecentItems.addFile(url)
            if let range = location.range.utf16Range(in: document.content), editorVC.selectUTF16Range(range) {
                recordJump(from: origin)
            }
        } catch {
            if let window { LocalizedIssue.alert(error).beginSheetModal(for: window, completionHandler: nil) }
        }
    }

    func dismissFloatingPickers(_ outcome: QuickOpenPanel.Dismissal = .cancelled) {
        floatingPickers.dismiss(outcome)
    }

    func handleExplorerShortcut(_ event: NSEvent) -> Bool { explorer?.handleShortcut(event) == true }

    func applyExplorerOperation(_ operation: WorkspaceFileOperation) throws -> URL {
        guard let explorer else { throw PluginRegistry.ActivationError.disabled(ModuleID.explorer.rawValue) }
        return try explorer.applyOperation(operation)
    }

    func installCLI() {
        requestPlugin(.shell) { [weak self] in self?.shellPlugin?.install() }
    }

    func openExternalFile(_ url: URL) -> Bool {
        let handoff = url.pathExtension.lowercased() == "litehandoff"
        if handoff, !modules.isEnabled(id: ModuleID.shell.rawValue) { return false }
        if deferredRestore != nil {
            performAfterStartup { _ = $0.openExternalFile(url) }
            return true
        }
        if delayingPluginDemand { restoreSession() }
        if handoff {
            requestPlugin(.shell) { [weak self] in self?.shellPlugin?.accept(url) }
        } else {
            openFile(url)
        }
        return true
    }

    func previewRoute(for url: URL) -> PreviewFileRoute? {
        guard modules.isEnabled(id: ModuleID.mediaPreview.rawValue) else { return nil }
        return Builtins.previewRoute(for: url)
    }

    func supportsTextLocation(at url: URL) -> Bool { Builtins.previewRoute(for: url)?.editable ?? true }

    func openEditableSource(at url: URL, document: Document) throws {
        guard document.isAssetPlaceholder else { return }
        if let mediaPreview, let tab = editorLayout.focusedPane.activeTab {
            try mediaPreview.openSource(for: tab)
        } else {
            try documents.openAssetSource(id: document.id)
            if let tab = editorLayout.focusedPane.activeTab { restoredMediaStates[tab.id] = .init(source: true) }
        }
    }

    func updateMediaPreviews(focus: Bool = false) {
        guard !restoringLayout, !delayingPluginDemand else { return }
        if let mediaPreview {
            mediaPreview.restore(restoredMediaStates)
            restoredMediaStates.removeAll()
            mediaPreview.reconcile(focus: focus)
            return
        }
        guard editorLayout.allPanes.contains(where: { pane in
            pane.activeTab.flatMap { documents.document(id: $0.documentID)?.fileURL }.flatMap(previewRoute(for:)) != nil
        }) else { return }
        requestPlugin(.mediaPreview)
    }

    func toggleSVGSource(showSource: Bool) { mediaPreview?.toggleSVGSource(showSource: showSource) }
    func toggleTableSource(showSource: Bool) { mediaPreview?.toggleTableSource(showSource: showSource) }

    func runStructuredDataCommand(_ command: CommandID) {
        let target = documents.activeDocument.map(PluginDocumentRevision.init)
        if command == .previewTable {
            requestPlugin(.mediaPreview) { [weak self] in
                guard let self, self.documents.activeDocument.map(PluginDocumentRevision.init) == target else { return }
                self.toggleTableSource(showSource: false)
            }
            return
        }
        let minify = command == .minifyJSON
        if let mediaPreview {
            _ = mediaPreview.formatJSON(minify: minify)
        } else {
            formatTask = Task { [weak self] in
                guard let self, let plugin = try? await self.modules.activate(id: ModuleID.mediaPreview.rawValue) as? any MediaPreviewPlugin,
                      !Task.isCancelled, self.documents.activeDocument.map(PluginDocumentRevision.init) == target else { return }
                await plugin.formatJSON(minify: minify)?.value
            }
        }
    }

    func toggleMarkdownPreview() {
        guard canToggleMarkdownPreview else { return }
        let pane = editorLayout.focusedPaneID
        let source = documents.activeDocument.map(PluginDocumentRevision.init)
        Task { [weak self] in
            guard let self, let plugin = try? await self.modules.activate(id: ModuleID.mediaPreview.rawValue) as? any MediaPreviewPlugin,
                  self.canToggleMarkdownPreview, self.editorLayout.focusedPaneID == pane,
                  self.documents.activeDocument.map(PluginDocumentRevision.init) == source else { return }
            try? await plugin.toggleMarkdownPreview()
        }
    }

    func refreshCommands() {
        commandPalette?.refreshCommands()
    }

    func hideFindBar() { workspaceVC.setFindBarVisible(false) }
}

@MainActor
final class WindowPluginContributions {
    weak var window: WindowCoordinator?

    func receive(_ instance: PluginInstance, _ contribution: PluginContribution) {
        guard let window else { return }
        switch contribution {
        case let .view(slot, factory):
            window.pluginViews.update(slot, instance: instance, factory: factory, in: window)
        case let .actions(revision, actions):
            window.pluginActions[instance, default: [:]][revision.documentID] = actions.isEmpty ? nil : actions
            if window.pluginActions[instance]?.isEmpty == true { window.pluginActions[instance] = nil }
        case let .status(id, status):
            window.pluginStatus[instance, default: [:]][id] = status
            if window.pluginStatus[instance]?.isEmpty == true { window.pluginStatus[instance] = nil }
        case let .activity(_, activity):
            if let activity { window.logActivity([activity.title, activity.detail].compactMap { $0 }.joined(separator: " · ")) }
        case let .decorations(revision, decorations):
            window.updatePluginDecorations(decorations, for: revision, from: instance)
        }
    }
}

extension WindowCoordinator {
    fileprivate func updatePluginDecorations(_ decorations: [PluginDecoration],
                                             for revision: PluginDocumentRevision, from instance: PluginInstance) {
        let id = revision.documentID
        let old = pluginDecorations[id]?[instance] ?? []
        pluginDecorations[id, default: [:]][instance] = decorations.isEmpty ? nil : decorations
        if pluginDecorations[id]?.isEmpty == true { pluginDecorations[id] = nil }

        let changes = old + decorations
        let remaining = pluginDecorations[id]?.values.flatMap { $0 } ?? []
        guard let document = documents.document(id: id) else { return }
        if changes.contains(where: { if case .diagnostic = $0 { return true }; return false }) {
            let diagnostics = remaining.compactMap { decoration -> EditorDiagnostic? in
                guard case let .diagnostic(range, severity, message, source) = decoration,
                      let editorSeverity = EditorDiagnostic.Severity(rawValue: severity.rawValue) else { return nil }
                return EditorDiagnostic(range: range, severity: editorSeverity, message: message, source: source)
            }
            activeEditor.setDiagnostics(diagnostics, for: id, revision: document.revision)
        }
        if changes.contains(where: { if case .lineChange = $0 { return true }; return false }) {
            let markers = remaining.compactMap { decoration -> LineChangeMarker? in
                guard case let .lineChange(marker) = decoration else { return nil }
                return marker
            }
            for pane in panes.values where pane.editor.presentedDocumentID == id {
                if markers.isEmpty { pane.editor.clearLineChanges() }
                else { pane.editor.setLineChanges(markers, for: id, revision: document.revision) }
            }
        }
    }
}
