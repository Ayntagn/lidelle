import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    func handle(_ event: EditorEvent) {
        if let settingsWindow {
            switch event {
            case .moduleActivated, .moduleDeactivated, .pluginStateChanged: settingsWindow.refreshPlugins()
            default: break
            }
        }
        switch event {
        case let .workspaceOpened(url):
            dismissFloatingPickers(.superseded)
            welcomeRequested = false
            updateWelcome()
            workspaceReadTask?.cancel()
            explorer?.updateWorkspace(url)
            updateToolbarTitle()
            refreshBreadcrumbs()
            refreshInspectorFile()
            updateVisiblePlugins()
            scheduleSessionSave()
        case .paneLayoutChanged:
            let tree = editorLayout
            shellPlugin?.reconcile(tree)
            let retiredDiff = diffPane.flatMap { tree.pane(id: $0.id) == nil ? diffViewer : nil }
            reconcilingPanes = true
            workspaceVC.reconcile(tree)
            reconcilingPanes = false
            updateWelcome()
            updatePaneMinimumSize()
            retiredDiff?.onClose?()
            rebuildTabs()
            refreshBreadcrumbs()
            refreshCommands()
            updateVisiblePlugins()
            scheduleSessionSave()
        case .paneFocusChanged:
            workspaceVC.updateFocus(editorLayout.focusedPaneID)
            refreshFocusedContext()
            refreshCommands()
            scheduleSessionSave()
        case .activeDocumentChanged:
            if documents.activeDocumentID != nil { leaveWelcome() }
            refreshFocusedContext()
        case let .documentEditabilityChanged(id):
            if let document = documents.document(id: id) { updateTabs(for: document) }
            refreshCommands()
        case let .documentContentChanged(id, revision):
            if let document = documents.document(id: id) { updateTabModifications(for: document) }
            for pane in panes.values where editorLayout.activeDocumentID(in: pane.id) == id {
                pane.breadcrumbs.advanceDocumentRevision(id: id, revision: revision)
            }
            if id == documents.activeDocumentID {
                if workspaceVC.isFindVisible { findBar?.scheduleCountRefresh() }
                refreshInspectorFile(after: .milliseconds(180))
            }
        case let .documentSaved(id, _, _), let .documentFileURLChanged(id):
            guard let document = documents.document(id: id) else { return }
            updateTabs(for: document)
            refreshBreadcrumbs()
            scheduleSessionSave()
            if id == documents.activeDocumentID {
                window?.title = "Lidelle — \(document.displayName)"
                updateActiveStatusLanguage()
                updateToolbarTitle()
                refreshInspectorFile()
                updateVisiblePlugins()
            }
        case let .documentDiskStateChanged(id):
            guard let document = documents.document(id: id) else { return }
            updateTabs(for: document)
            for pane in panes.values where editorLayout.activeDocumentID(in: pane.id) == id {
                refreshDiskBanner(in: pane)
            }
        case let .documentLanguageChanged(id):
            for pane in panes.values where editorLayout.activeDocumentID(in: pane.id) == id {
                pane.breadcrumbs.clearSymbols()
            }
            if let document = documents.activeDocument, document.id == id {
                updateInspectorSymbol(nil)
                updateActiveStatusLanguage()
                refreshInspectorFile()
                updateVisiblePlugins()
            }
        case .moduleActivated(ModuleID.mediaPreview.rawValue):
            updateMediaPreviews()
            if showsMediaPreview, let responder = window?.firstResponder as? NSView,
               responder.isDescendant(of: focusedPane.editor.view) {
                focusEditorResponder()
            }
        case .moduleActivated(ModuleID.languageSupport.rawValue):
            for pane in panes.values { configureLanguageCallbacks(for: pane) }
            refreshInspector()
            refreshLanguageServerBadge()
        case .moduleDeactivated(ModuleID.languageSupport.rawValue):
            for pane in panes.values { configureLanguageCallbacks(for: pane) }
            refreshLanguageServerBadge()
        case let .moduleDeactivated(id) where currentPanel.id.rawValue == id:
            sidebarHost.clear()
        case let .moduleSettingsChanged(change):
            handleSettingsChange(change)
        default:
            break
        }
    }

    func handleSettingsChange(_ change: ModuleSettingsStore.Change) {
        if change == .appearanceMode { applyAppearance() }
        if change == .viewportAid(.overviewBar), workspaceVC.isFindVisible {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.workspaceVC.isFindVisible else { return }
                self.findBar?.refreshCount()
            }
        }
        settingsWindow?.refresh()
        refreshCommands()
        if change == .lspStartupMode, settings.lspStartupMode != .automatic {
            pluginActivationTasks.removeValue(forKey: ModuleID.languageSupport.rawValue)?.cancel()
        }
        if case let .enabled(module, enabled) = change {
            updateSidebarAvailability()
            if !enabled {
                if requestedPanel.id.rawValue == module.rawValue { requestedPanel = .explorer }
                if currentPanel.id.rawValue == module.rawValue {
                    sidebarHost.clear()
                    if module != .explorer, isSidebarVisible { showSidebarPanel(.explorer) }
                }
                if module == .mediaPreview { fallBackToEditableSource() }
            }
            if enabled { updateVisiblePlugins() }
            else if module == .languageSupport { refreshLanguageServerBadge() }
        } else if change == .lspStartupMode || change == .languageServers || change == .goplsPath
                    || change == .inlineBlame || change == .viewportAid(.gitGutterBars) {
            updateVisiblePlugins()
        }
    }

    private func fallBackToEditableSource() {
        for pane in panes.values {
            pane.setMediaPreview(nil)
            pane.setMarkdownPreview(nil)
            pane.breadcrumbs.showTablePreviewAction(nil)
        }
        for document in documents.documents where document.isAssetPlaceholder {
            guard let url = document.fileURL, Builtins.previewRoute(for: url)?.editable == true else { continue }
            try? documents.openAssetSource(id: document.id)
        }
        updateActiveStatusLanguage()
        if !showingDiff { focusEditorResponder() }
    }

    func applyWorkspaceChanges(_ changes: WorkspacePathChanges) {
        guard workspace.rootURL?.path == changes.root.path, !isClosing else { return }
        workspace.refreshFileIndex(for: changes)
        explorer?.refresh(changes)
        if changes.requiresRescan || !changes.entries.isEmpty { quickOpen?.refreshFiles() }
        mediaPreview?.refreshTableAssets { url in
            (changes.requiresRescan && WorkspacePathChanges.accepts(url, in: changes.root)) ||
                changes.documents.contains { WorkspacePathChanges.accepts(url, in: $0) }
        }
        let configurationFiles = changes.documents.filter { $0.lastPathComponent == ".editorconfig" }
        if changes.requiresRescan || !configurationFiles.isEmpty {
            for url in configurationFiles { EditorConfigResolver.shared.invalidate(changedAt: url) }
            for pane in panes.values { pane.editor.refreshEditorConfig() }
            refreshInspectorFile()
        }
        let previous = workspaceReadTask
        workspaceReadTask = Task { [weak self, documents] in
            await previous?.value
            guard let self, !Task.isCancelled, !self.isClosing,
                  self.workspace.rootURL?.path == changes.root.path else { return }
            await documents.refreshFilesFromDisk(matching: changes)
        }
    }

    func refreshOpenFilesFromDisk() {
        let ids = Set(editorLayout.allPanes.compactMap { $0.activeTab?.documentID })
        Task { [weak self] in
            guard let self, !self.isClosing else { return }
            for id in ids { await self.documents.refreshFileFromDisk(id: id) }
        }
    }

    func installEditorPreferenceCommands() {
        commands.register(.init(id: CommandID("editor.toggle.inlinePrediction"),
                                title: "Toggle Inline Code Prediction", category: "Editor")) { [weak self] in
            guard let settings = self?.settings else { return }
            settings.inlinePredictionEnabled.toggle()
        }
        for aid in ViewportAid.allCases {
            let id = CommandID("editor.toggle.\(aid.rawValue)")
            commands.register(.init(id: id, title: "Toggle \(aid.title)", category: "Editor")) { [weak self] in
                guard let settings = self?.settings else { return }
                settings.setViewportAid(aid, enabled: !settings.isViewportAidEnabled(aid))
            }
        }
        for mode in InvisibleCharactersMode.allCases {
            commands.register(.init(id: CommandID("editor.whitespace.\(mode.rawValue)"), title: mode.commandTitle,
                                    category: "Editor", keywords: ["invisibles", "spaces", "tabs"])) { [weak self] in
                self?.settings.invisibleCharactersMode = mode
            }
        }
        commands.register(.init(id: CommandID("editor.language.automatic"), title: "Detect Language Automatically",
                                category: "Editor", isEnabled: { [weak self] in self?.documents.activeDocument != nil })) { [weak self] in
            guard let self, let id = self.documents.activeDocumentID else { return }
            self.documents.setLanguage(nil, for: id)
        }
        for language in DocumentLanguage.allCases {
            let id = CommandID("editor.language.\(language.rawValue)")
            let title = "Set Language to \(language.displayName)"
            commands.register(.init(id: id, title: title, category: "Editor",
                                    keywords: ["Set Language", language.displayName],
                                    isEnabled: { [weak self] in self?.documents.activeDocument != nil })) { [weak self] in
                guard let self, let id = self.documents.activeDocumentID else { return }
                self.documents.setLanguage(language, for: id)
            }
        }
    }

    func applyFormatting(to document: Document, in editor: EditorViewController, named action: String,
                         edits: @escaping @MainActor () async throws -> [EditorTextEdit]) -> Task<Void, Never> {
        formatTask?.cancel()
        let task = Task { [weak self, weak editor] in
            do {
                let edits = try await edits()
                try Task.checkCancellation()
                guard let self, !self.isClosing, let editor, editor.presentedDocumentID == document.id,
                      editor.hasExplicitDocumentBinding ? editor.acceptsEditorCommands : self.documents.activeDocumentID == document.id,
                      let current = self.documents.document(id: document.id),
                      current.revision == document.revision, current.language == document.language,
                      current.fileURL == document.fileURL, !edits.isEmpty else { return }
                guard editor.applyTextEdits(edits, to: document.id, revision: document.revision,
                                            actionName: L10n.text(action)) else {
                    self.logActivity(L10n.format("Format · %@ · The editor could not apply the edits.", document.displayName))
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.logActivity(L10n.format("Format · %@ · %@", document.displayName, LocalizedIssue.message(error)))
            }
        }
        formatTask = task
        return task
    }
}
