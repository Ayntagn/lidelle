import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    static func applyRestoredZoom(to window: NSWindow) {
        guard let frame = (window.screen ?? NSScreen.main)?.visibleFrame, window.frame != frame else { return }
        window.setFrame(frame, display: false, animate: false)
    }

    func scheduleSessionSave() {
        guard hasRestoredSession, !terminating else { return }
        sessionSaveTask?.cancel()
        sessionSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) }
            catch { return }
            self?.saveSession()
        }
    }

    func saveSession() {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        var carets: [PaneID: [DocumentID: Int]] = [:]
        var views: [PaneID: [DocumentID: SessionEditorViewState]] = [:]
        for state in editorLayout.allPanes {
            guard let pane = workspaceVC.splitContainer.panes[state.id] else { continue }
            for tab in state.tabs {
                let id = tab.documentID
                let viewport = pane.editor.viewportState(for: id)
                carets[state.id, default: [:]][id] = viewport?.caretOffset ?? 0
                views[state.id, default: [:]][id] = viewport?.sessionState
            }
        }
        let files = documents.documents.compactMap(\.fileURL)
        var cursors: [String: Int] = [:]
        for document in documents.documents {
            if let path = document.fileURL?.path {
                cursors[path] = carets[editorLayout.focusedPaneID]?[document.id]
            }
        }
        sessions.save(SessionSnapshot(
            folder: workspace.rootURL, files: files, activeFile: documents.activeDocument?.fileURL,
            cursors: cursors, windowZoomed: window?.isZoomed ?? false,
            layout: documents.makeSessionLayout(caretOffsets: carets, viewStates: views,
                                                mediaStates: mediaPreview?.snapshot() ?? restoredMediaStates)))
    }

    func showStartupWindow() {
        guard deferredRestore == nil else { return }
        guard let snapshot = startupSessionSnapshot, !showsWelcome else {
            restoreSession()
            showWindow(nil)
            return
        }
        let paneID = editorLayout.focusedPaneID
        let previewsEnabled = modules.isEnabled(id: ModuleID.mediaPreview.rawValue)
        deferredRestore = Task { [weak self] in
            let preparation = Task.detached(priority: .userInitiated) {
                let folder = snapshot.restorableFolder
                let layout = DocumentStore.prepareSessionLayout(snapshot, defaultPaneID: paneID) { url in
                    previewsEnabled && Builtins.previewRoute(for: url) != nil ? Document(assetURL: url) : nil
                }
                return (folder, layout)
            }
            let (folder, layout) = await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            guard let self, !Task.isCancelled, !self.isClosing, !self.hasRestoredSession else { return }
            self.deferredRestore = nil
            self.finishRestoring(snapshot, folder: folder, prepared: layout)
            // The active files were just read by the restoration task.
            self.skipRestoredFilesRefreshOnNextKey = true
            self.showWindow(nil)
            let actions = self.startupActions
            self.startupActions.removeAll()
            for action in actions where !self.isClosing { action(self) }
        }
    }

    func performAfterStartup(_ action: @escaping (WindowCoordinator) -> Void) {
        if deferredRestore != nil { startupActions.append(action) }
        else { action(self) }
    }

    func cancelStartupRestore() {
        deferredRestore?.cancel()
        deferredRestore = nil
        startupActions.removeAll()
    }

    func restoreSession() {
        guard !hasRestoredSession, deferredRestore == nil else { return }
        let snapshot = startupSessionSnapshot ?? sessions.load()
        let prepared = DocumentStore.prepareSessionLayout(snapshot, defaultPaneID: editorLayout.focusedPaneID) { url in
            self.previewRoute(for: url) != nil ? Document(assetURL: url) : nil
        }
        finishRestoring(snapshot, folder: snapshot.restorableFolder, prepared: prepared)
    }

    private func finishRestoring(_ snapshot: SessionSnapshot, folder: URL?, prepared: SessionPaneLayout.Prepared?) {
        restoringLayout = true
        if startupSessionSnapshot == nil, snapshot.windowZoomed, let window {
            Self.applyRestoredZoom(to: window)
        }
        startupSessionSnapshot = nil
        if let folder { openFolderDirect(folder) }
        var views: [PaneID: [DocumentID: SessionEditorViewState]] = [:]
        let carets = prepared.map {
            documents.restoreSessionLayout($0, viewStates: { views = $0 },
                                           mediaStates: { self.restoredMediaStates = $0 })
        } ?? [:]
        if !views.isEmpty || carets.values.contains(where: { !$0.isEmpty }) {
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        for paneID in Set(carets.keys).union(views.keys) {
            guard let pane = workspaceVC.splitContainer.panes[paneID] else { continue }
            let states = views[paneID] ?? [:]
            let offsets = carets[paneID] ?? [:]
            for (documentID, offset) in offsets where states[documentID] == nil {
                pane.editor.setCaretOffset(offset, for: documentID)
            }
            for (documentID, state) in states {
                pane.editor.setViewportState(EditorViewportState(session: state), for: documentID)
            }
            if let active = editorLayout.activeDocumentID(in: paneID), states[active] != nil || offsets[active] != nil {
                pane.editor.restoreViewportBeforePresentation()
            }
        }
        for url in documents.documents.compactMap(\.fileURL) { RecentItems.addFile(url) }
        hasRestoredSession = true
        restoringLayout = false
        delayingPluginDemand = false
        updateWelcome()
        focusEditorResponder()
        updateVisiblePlugins()
    }
}
