import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    var reviewWindow: (any ReviewWindowPlugin)? {
        modules.activePlugin(id: ModuleID.reviewWindow.rawValue) as? any ReviewWindowPlugin
    }

    var commandReviewWindow: NSWindow? {
        guard let key = NSApp.keyWindow, let reviewWindow else { return nil }
        if reviewWindow.validate(.closeTab, in: key) != nil { return key }
        guard key === commandPalette, let parent = key.parent,
              reviewWindow.validate(.closeTab, in: parent) != nil else { return nil }
        return parent
    }

    var canShowReviewWindow: Bool {
        !isClosing && window?.attachedSheet == nil && modules.isEnabled(id: ModuleID.reviewWindow.rawValue)
    }

    func configureReviewCallbacks(for pane: EditorPaneViewController) {
        let id = pane.id
        pane.editor.onLineChangeClick = { [weak self] line in self?.openGutterDiff(in: id, line: line) }
        pane.editor.lineChangeMenu = { [weak self] line in
            guard self?.canShowReviewWindow == true else { return nil }
            let menu = NSMenu()
            menu.addItem(WorkspaceMenuItem(title: L10n.text("Review Hunk")) { [weak self] in
                self?.openGutterDiff(in: id, line: line)
            })
            return menu
        }
        pane.editor.onPeekDefinitionClick = { [weak self, weak editor = pane.editor] offset in
            guard let self, let editor, self.canShowReviewWindow,
                  self.modules.isEnabled(id: ModuleID.languageSupport.rawValue) else { return false }
            self.peekReviewDefinition(in: editor, at: offset)
            return true
        }
    }

    func showReview(_ request: ReviewRequest, from source: NSView?) {
        guard canShowReviewWindow else { return }
        let root = workspace.rootURL
        requestPlugin(.reviewWindow) { [weak self, weak source] in
            guard let self, self.workspace.rootURL == root else { return }
            self.reviewWindow?.show(request, from: source)
        }
    }

    func reviewActiveDocument() {
        guard !showingDiff, !showsMediaPreview, let id = editorLayout.focusedDocumentID else { return }
        reviewTab(id, in: editorLayout.focusedPaneID)
    }

    func peekReviewDefinition(in editor: EditorViewController, at offset: Int) {
        guard canShowReviewWindow, let document = editor.reviewDocument,
              let sourceWindow = editor.view.window else { return }
        let revision = PluginDocumentRevision(document)
        requestPlugin(.languageSupport) { [weak self, weak editor, weak sourceWindow] in
            guard let self, let editor, let sourceWindow, editor.view.window === sourceWindow,
                  editor.reviewDocument.map(PluginDocumentRevision.init) == revision else { return }
            self.languageSupport?.peekDefinition(in: editor, offset: offset)
        }
    }

    func saveReviewDocument(in editor: EditorViewController, chooseLocation: Bool) {
        guard editor.isDocumentEditable, let id = editor.presentedDocumentID,
              let document = documents.document(id: id) else { return }
        editor.finishMarkedText()
        if chooseLocation || document.fileURL == nil {
            saveAs(id: id, sheetWindow: editor.view.window)
        } else {
            _ = save(id: id)
        }
    }

    func canFormatReviewDocument(in editor: EditorViewController) -> Bool {
        Builtins.canFormatReviewDocument(in: editor, workspace: self)
    }

    func formatReviewDocument(in editor: EditorViewController) {
        Builtins.formatReviewDocument(in: editor, workspace: self, language: languageSupport)
    }

    func reviewTab(_ id: DocumentID, in paneID: PaneID) {
        guard canShowReviewWindow, let pane = panes[paneID], let document = documents.document(id: id),
              !document.isAssetPlaceholder else { return }
        let editor = pane.editor
        let state = editor.viewportState(for: id)
        var target = ReviewLocation(documentID: id, url: document.fileURL, revision: document.revision, viewport: state)
        if let state, document.isContentLoaded {
            target.capture(state, in: document)
        }
        showReview(.source([target], selected: 0), from: pane.view)
    }

    func promoteReviewLocation(_ location: ReviewLocation) throws -> Bool {
        let origin = displayedLocation
        let pane = editorLayout.focusedPaneID
        let document: Document
        if let id = location.documentID, let existing = documents.document(id: id) {
            guard !existing.isAssetPlaceholder else { return false }
            if let url = existing.fileURL {
                document = try promoteFile(url)
            } else {
                documents.updatePaneTree { $0.openDocument(id, in: pane, inNewTab: true) { _ in false } }
                selectTab(.document(id), in: pane)
                document = existing
            }
        } else if let url = location.url {
            document = try promoteFile(url)
        } else {
            return false
        }
        guard editorVC.presentedDocumentID == document.id else { return false }
        editorVC.setViewportState(location.resolvedViewport(in: document), for: document.id, revealingSelection: true)
        recordJump(from: origin)
        return true
    }

    private func promoteFile(_ url: URL) throws -> Document {
        guard supportsTextLocation(at: url) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        // A review source can be an editable preview such as Markdown or SVG.
        let document = try documents.openFile(url: url, inNewTab: true)
        leaveWelcome()
        setDiffVisible(false)
        updateMediaPreviews()
        if showsMediaPreview { try openEditableSource(at: url, document: document) }
        RecentItems.addFile(url)
        return document
    }
}
