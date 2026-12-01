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

    func restoreAfterFirstFrame() {
        window?.displayIfNeeded()
        deferredRestore = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, !self.isClosing, !self.hasRestoredSession else { return }
            self.restoreSession()
        }
    }

    func restoreSession() {
        guard !hasRestoredSession else { return }
        restoringLayout = true
        defer {
            restoringLayout = false
            delayingPluginDemand = false
            updateVisiblePlugins()
        }
        let snapshot = startupSessionSnapshot ?? sessions.load()
        if startupSessionSnapshot == nil, snapshot.windowZoomed, let window {
            Self.applyRestoredZoom(to: window)
        }
        startupSessionSnapshot = nil
        if let folder = snapshot.folder {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
                openFolderDirect(folder)
            }
        }
        var views: [PaneID: [DocumentID: SessionEditorViewState]] = [:]
        let carets = documents.restoreSessionLayout(snapshot, viewStates: { views = $0 }, asset: { url in
            guard self.previewRoute(for: url) != nil else { return nil }
            return Document(assetURL: url)
        }, mediaStates: { self.restoredMediaStates = $0 })
        for (paneID, offsets) in carets {
            guard let pane = workspaceVC.splitContainer.panes[paneID] else { continue }
            for (documentID, offset) in offsets where views[paneID]?[documentID] == nil {
                pane.editor.setCaretOffset(offset, for: documentID)
            }
        }
        for (paneID, states) in views {
            guard let pane = workspaceVC.splitContainer.panes[paneID] else { continue }
            for (documentID, state) in states {
                pane.editor.setViewportState(EditorViewportState(session: state), for: documentID)
            }
        }
        for url in documents.documents.compactMap(\.fileURL) { RecentItems.addFile(url) }
        focusEditorResponder()
        hasRestoredSession = true
    }
}
