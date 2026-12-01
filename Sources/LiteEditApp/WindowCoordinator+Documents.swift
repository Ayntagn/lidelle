import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    func confirmWindowClose(_ completion: @escaping (Bool) -> Void) {
        if approvedWindowClose { completion(true); return }
        reviewWindow?.finishMarkedText()
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.finishMarkedText() }
        confirmOutstandingEdits(approved: [:], completion)
    }

    func confirmOutstandingEdits(approved: [DocumentID: Int], _ completion: @escaping (Bool) -> Void) {
        guard let window, window.attachedSheet == nil, !confirmingClose else { completion(false); return }
        guard let dirty = documents.documents.first(where: {
            $0.isModified && !$0.isStreaming && approved[$0.id] != $0.revision
        }) else {
            completion(true)
            return
        }
        confirmingClose = true
        confirmClose(dirty, window) { [weak self] response in
            guard let self else { completion(false); return }
            self.confirmingClose = false
            let proceed = { self.confirmOutstandingEdits(approved: approved, completion) }
            switch response {
            case .alertFirstButtonReturn:
                if dirty.fileURL == nil {
                    self.saveAs(id: dirty.id, afterSave: proceed, afterCancel: { completion(false) })
                } else if self.save(id: dirty.id) { proceed() }
                else { completion(false) }
            case .alertSecondButtonReturn:
                var next = approved
                next[dirty.id] = dirty.revision
                self.confirmOutstandingEdits(approved: next, completion)
            default:
                completion(false)
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if approvedWindowClose { return true }
        reviewWindow?.finishMarkedText()
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.finishMarkedText() }
        guard documents.documents.contains(where: { $0.isModified && !$0.isStreaming }) else { return true }
        confirmOutstandingEdits(approved: [:]) { [weak self, weak sender] approved in
            guard let self, let sender, approved else { return }
            self.approvedWindowClose = true
            sender.performClose(nil)
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        reviewWindow?.closeAll()
        recentTabSwitcher?.dismiss()
        dismissFloatingPickers(.superseded)
        workspaceReadTask?.cancel()
        diskComparisonTask?.cancel()
        cancelStartupRestore()
        if hasRestoredSession { saveSession() }
        restoredMediaStates = mediaPreview?.snapshot() ?? restoredMediaStates
        approvedWindowClose = true
        cancelPluginDemand()
        modules.shutdown()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        sourceControl?.updateContext(force: true)
        refreshInlineBlame(line: nil, force: true)
        let refreshFiles = !skipRestoredFilesRefreshOnNextKey
        skipRestoredFilesRefreshOnNextKey = false
        if explorer == nil, refreshFiles { refreshOpenFilesFromDisk() }
    }

    func windowDidResignKey(_ notification: Notification) {
        recentTabSwitcher?.dismiss()
        for pane in panes.values { pane.editor.dismissHoverIfWindowResigned() }
    }

    func prepareForTermination() async {
        reviewWindow?.closeAll()
        if hasRestoredSession { saveSession() }
        restoredMediaStates = mediaPreview?.snapshot() ?? restoredMediaStates
        terminating = true
        cancelStartupRestore()
        workspaceReadTask?.cancel()
        diskComparisonTask?.cancel()
        formatTask?.cancel()
        cancelPluginDemand()
        for task in modules.shutdown() { await task.value }
    }

    func rebuildTabs() {
        for state in editorLayout.allPanes {
            guard let pane = workspaceVC.splitContainer.panes[state.id] else { continue }
            var items = state.tabs.compactMap { documents.document(id: $0.documentID).map(tabItem) }
            if diffPane === pane { items.insert(TabItem(id: .diff, title: diffTitle, isModified: false), at: 0) }
            let ids = Set(items.map(\.id))
            for previous in pane.tabBar.tabs where !ids.contains(previous.id) { pane.history.remove(previous.id) }
            let selected = pane.showingDiff ? TabID.diff : editorLayout.activeDocumentID(in: state.id).map(TabID.document)
            pane.tabBar.setTabs(items, selectedID: selected)
        }
    }

    // MARK: - Documents

    func newDocument() {
        setDiffVisible(false)
        documents.newDocument()
        editorVC.focus()
    }

    func openDocument() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            panel.urls.forEach { self?.openFile($0) }
        }
    }

    func openFile(_ url: URL, inNewTab: Bool = true) {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            openFolderDirect(url)
            return
        }
        do {
            _ = try openFileInPane(url, inNewTab: inNewTab)
        } catch {
            LocalizedIssue.alert(error).runModal()
        }
    }

    @discardableResult
    func openFileInPane(_ url: URL, inNewTab: Bool) throws -> Document {
        let previous = documents.activeDocumentID
        let preview = previewRoute(for: url)
        if preview != nil {
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isReadableKey, .isRegularFileKey])
            guard values.isReadable == true, values.isRegularFile == true else { throw CocoaError(.fileReadNoPermission) }
        }
        let opened = try documents.openFile(url: url, inNewTab: inNewTab, asAsset: preview != nil)
        leaveWelcome()
        if preview != nil { hideFindBar() }
        setDiffVisible(false)
        updateMediaPreviews(focus: preview != nil)
        RecentItems.addFile(url)
        if opened.id == previous { explorer?.revealFile(url) }
        return opened
    }

    var canSaveCurrentDocument: Bool {
        guard !showingDiff, !showsMediaPreview, let document = documents.activeDocument else { return false }
        return !document.isStreaming && !document.isAssetPlaceholder
    }

    func saveDocument() {
        guard canSaveCurrentDocument else { return }
        editorVC.finishMarkedText()
        guard let document = documents.activeDocument else { return }
        if document.fileURL == nil {
            saveAs(id: document.id)
        } else {
            _ = save(id: document.id)
        }
    }

    func saveDocumentAs() {
        guard canSaveCurrentDocument else { return }
        editorVC.finishMarkedText()
        guard let id = documents.activeDocumentID else { return }
        saveAs(id: id)
    }

    func save(id: DocumentID) -> Bool {
        do {
            try documents.save(id: id)
            return true
        } catch is DocumentDiskConflict {
            return false
        } catch {
            LocalizedIssue.alert(error).runModal()
            return false
        }
    }

    func saveAs(id: DocumentID, sheetWindow: NSWindow? = nil, afterSave: (() -> Void)? = nil, afterCancel: (() -> Void)? = nil) {
        guard let window = sheetWindow ?? window, documents.document(id: id) != nil else { afterCancel?(); return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url,
                  self.documents.document(id: id) != nil else { afterCancel?(); return }
            do {
                try self.documents.save(id: id, to: url)
                RecentItems.addFile(url)
                afterSave?()
            } catch {
                LocalizedIssue.alert(error).runModal()
                afterCancel?()
            }
        }
    }

    func closeCurrentTab() {
        guard let selectedTab else { return }
        closeTab(selectedTab, in: editorLayout.focusedPaneID)
    }

    func closeTab(_ tab: TabID, in id: PaneID) {
        switch tab {
        case let .document(documentID):
            guard let tab = editorLayout.pane(id: id)?.tabs.first(where: { $0.documentID == documentID }) else { return }
            requestClose { $0.closeTab(tab.id, in: id) }
        case .diff:
            if diffPane?.id == id { diffViewer?.onClose?() }
        }
    }

    func requestClose(approved: [DocumentID: Int] = [:], _ change: @escaping (inout EditorPaneTree) -> Void) {
        guard let window, window.attachedSheet == nil, !confirmingClose else { return }
        if deferPaneChangeForFind({ $0.requestClose(approved: approved, change) }) { return }
        reviewWindow?.finishMarkedText()
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.finishMarkedText() }
        var candidate = editorLayout
        change(&candidate)
        guard candidate != editorLayout else { return }
        let remaining = candidate.referencedDocumentIDs
        guard let dirty = documents.documents.first(where: {
            $0.isModified && !$0.isStreaming && !remaining.contains($0.id) && approved[$0.id] != $0.revision
        }) else {
            documents.updatePaneTree(change)
            if documents.documents.isEmpty, workspace.rootURL != nil { newDocument() }
            if !workspaceVC.findHasFocus { focusEditorResponder() }
            return
        }

        confirmingClose = true
        confirmClose(dirty, window) { [weak self] response in
            guard let self else { return }
            self.confirmingClose = false
            guard let current = self.documents.document(id: dirty.id) else { return }
            let proceed: () -> Void = { [weak self] in self?.requestClose(approved: approved, change) }
            switch response {
            case .alertFirstButtonReturn:
                if current.fileURL == nil { self.saveAs(id: current.id, afterSave: proceed) }
                else if self.save(id: current.id) { proceed() }
            case .alertSecondButtonReturn:
                var approved = approved
                approved[dirty.id] = dirty.revision
                self.requestClose(approved: approved, change)
            default:
                break
            }
        }
    }

    static func showCloseConfirmation(_ document: Document, _ window: NSWindow,
                                              _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let alert = NSAlert()
        alert.messageText = L10n.format("Save changes to %@?", document.displayName)
        alert.informativeText = L10n.text("Your changes will be lost if you don't save them.")
        alert.addButton(withTitle: L10n.text("Save"))
        alert.addButton(withTitle: L10n.text("Don't Save"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.beginSheetModal(for: window, completionHandler: completion)
    }

    func openFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.beginSheetModal(for: window!) { [weak self] r in
            guard r == .OK, let url = p.url else { return }
            self?.openFolderDirect(url)
        }
    }

    func openFolderDirect(_ url: URL) {
        RecentItems.addFolder(url, in: recentDefaults)
        workspace.openFolder(url)
    }

    func refreshDiskBanner(in pane: EditorPaneViewController) {
        guard let id = editorLayout.activeDocumentID(in: pane.id), let document = documents.document(id: id) else {
            pane.showDiskState(.current)
            return
        }
        pane.showDiskState(document.diskState) { [weak self, weak pane] action in
            guard let self, let pane, self.editorLayout.activeDocumentID(in: pane.id) == id else { return }
            self.handleDiskAction(action, id: id, in: pane)
        }
    }

    func handleDiskAction(_ action: DiskChangeBanner.Action, id: DocumentID, in pane: EditorPaneViewController) {
        for attached in workspaceVC.splitContainer.panes.values where attached.editor.presentedDocumentID == id {
            attached.editor.finishMarkedText()
        }
        guard let document = documents.document(id: id), document.diskState == .changed else { return }
        switch action {
        case .keep: documents.resolveDiskChange(id: id, keepingLocal: true)
        case .reload:
            Task { [documents] in
                await documents.refreshFileFromDisk(id: id)
                guard documents.document(id: id)?.revision == document.revision else { return }
                documents.resolveDiskChange(id: id, keepingLocal: false)
            }
        case .compare:
            guard let disk = document.diskComparisonContent else { return }
            focusPane(pane.id, moveResponder: false)
            let viewer = DiffViewerViewController()
            let title = L10n.format("%@ · Disk Changes", document.displayName)
            viewer.onClose = { [weak self, weak viewer] in
                if let viewer { self?.dismissDiff(viewer) }
            }
            viewer.setSelection(title: title, scope: L10n.text("Disk → Local"), readOnly: true)
            presentDiff(title, viewer: viewer)
            diskComparisonTask = Task { [weak self, weak viewer] in
                do {
                    let result = try await DiskComparison.diff(disk: disk, local: document.content)
                    guard !Task.isCancelled, self?.documents.document(id: id)?.revision == document.revision else { return }
                    viewer?.show(sections: result.map { DiffSection(file: $0) })
                } catch {
                    if !Task.isCancelled { viewer?.showError(error) }
                }
            }
        }
    }
    func updateTabs(for document: Document) {
        let item = tabItem(document)
        for pane in workspaceVC.splitContainer.panes.values { pane.tabBar.updateTab(item) }
    }

    func updateTabModifications(for document: Document) {
        let id = TabID.document(document.id)
        let modified = document.isModified && !document.isStreaming
        for pane in panes.values { pane.tabBar.updateModification(for: id, isModified: modified) }
    }

    func documentTitle(_ document: Document) -> String {
        if document.isStreaming { return L10n.text("Standard Input (Receiving…)") }
        if document.fileURL == nil, document.inputWasTruncated { return L10n.text("Standard Input (Truncated)") }
        if document.diskState == .missing { return L10n.format("%@ (Deleted)", document.displayName) }
        return document.fileURL?.lastPathComponent ?? L10n.text("Untitled")
    }

    func tabItem(_ document: Document) -> TabItem {
        TabItem(id: .document(document.id), title: documentTitle(document),
                isModified: document.isModified && !document.isStreaming,
                       icon: document.fileURL.map(workspaceFileIcon) ?? .document)
    }
}
