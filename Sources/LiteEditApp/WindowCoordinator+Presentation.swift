import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    func refreshBreadcrumbs() {
        for pane in workspaceVC.splitContainer.panes.values { refreshBreadcrumbs(in: pane) }
    }

    func refreshBreadcrumbs(in pane: EditorPaneViewController) {
        refreshDiskBanner(in: pane)
        if pane.showingDiff {
            pane.breadcrumbs.showDiff(diffTitle)
        } else {
            let document = editorLayout.activeDocumentID(in: pane.id).flatMap(documents.document(id:))
            pane.breadcrumbs.showDocument(document)
            if let document, let symbols = languageSupport?.documentSymbols(for: document) {
                pane.breadcrumbs.updateSymbols(symbols, for: document, offset: pane.editor.selectedUTF16Range.location)
            } else {
                updateBreadcrumbCursor(in: pane)
            }
        }
    }

    func updateBreadcrumbCursor(in pane: EditorPaneViewController) {
        guard !pane.showingDiff else { return }
        let editor = pane.editor
        guard editor.presentedDocumentID == editorLayout.activeDocumentID(in: pane.id) else { return }
        let offset = editor.selectedUTF16Range.location
        pane.breadcrumbs.updateCursor(offset: offset) { editor.localEnclosingSymbols(at: offset) }
    }

    func refreshSplitButton() {
        for pane in workspaceVC.splitContainer.panes.values {
            pane.tabBar.updateSplit(label: L10n.text("Editor Split and Preview"), active: pane.showingDiff
                ? diffViewer?.isSideBySide == true : pane.hasMarkdownPreview)
        }
    }

    func showSplitMenu(in id: PaneID) {
        focusPane(id, moveResponder: false)
        var actions = splitActions(in: id, tab: nil)
        if showingDiff, let diffViewer {
            actions.append(TabMenuAction(title: diffViewer.isSideBySide ? L10n.text("Show Unified Diff") : L10n.text("Show Side-by-Side Diff")) {
                [weak diffViewer] in diffViewer?.toggleLayout()
            })
        } else if canToggleMarkdownPreview {
            actions.append(TabMenuAction(title: showsMarkdownPreview ? L10n.text("Hide Markdown Preview") : L10n.text("Show Markdown Preview")) {
                [weak self] in self?.toggleMarkdownPreview()
            })
        }
        tabBar.showSplitMenu(actions)
    }

    func presentDiff(_ title: String, viewer: DiffViewerViewController) {
        if diffViewer !== viewer || diffPane !== focusedPane {
            diskComparisonTask?.cancel()
            if let previous = diffViewer, let owner = diffPane {
                owner.setDiffVisible(false)
                owner.history.remove(.diff)
                owner.removeDiff(previous)
                refreshBreadcrumbs(in: owner)
            }
            diffViewer = viewer
            viewer.onLayoutChange = { [weak self] in self?.refreshSplitButton() }
            focusedPane.addDiff(viewer)
        }
        diffTitle = title
        setDiffVisible(true)
        refreshBreadcrumbs(in: focusedPane)
        updateToolbarTitle()
        rebuildTabs()
    }

    func dismissDiff(_ viewer: DiffViewerViewController) {
        guard diffViewer === viewer else { return }
        diskComparisonTask?.cancel()
        if let owner = diffPane {
            if owner === focusedPane { setDiffVisible(false) }
            else { owner.setDiffVisible(false) }
            owner.removeDiff(viewer)
            owner.history.remove(.diff)
        }
        diffViewer = nil
        rebuildTabs()
        refreshBreadcrumbs()
    }

    func setDiffVisible(_ visible: Bool) {
        guard showingDiff != visible, !visible || diffPane === focusedPane else { return }
        if visible {
            if workspaceVC.isFindVisible { findBarDismissed() }
            editorVC.captureViewport()
        }
        focusedPane.setDiffVisible(visible)
        refreshInlineBlame()
        updateMediaPreviews()
        diffViewer?.view.isHidden = !(diffPane?.showingDiff ?? false)
        refreshBreadcrumbs(in: focusedPane)
        tabBar.selectTab(id: selectedTab)
        recordTabVisit()
        if visible, let viewer = diffViewer {
            window?.makeFirstResponder(viewer.view)
            statusBar.updateCursor(line: 1, col: 1)
            statusBar.updateLanguage(.plainText)
        } else {
            focusEditorResponder()
            if !showsMediaPreview { editorVC.refreshCursor() }
            updateActiveStatusLanguage()
        }
        if showsGitBlame { sourceControl?.updateContext(force: false) }
        updateToolbarTitle()
        refreshInspector()
        refreshLanguageServerBadge()
        sourceControl?.updateContext(force: false)
    }

    func refreshFocusedContext() {
        let paneID = editorLayout.focusedPaneID
        let document = documents.activeDocument
        guard paneID != displayedPaneID || document?.id != displayedDocumentID else { return }
        if let previous = displayedPaneID, previous != paneID,
           let editor = workspaceVC.splitContainer.panes[previous]?.editor {
            editor.setBlameAnnotations([:], visible: false)
            editor.dismissHover()
        }
        displayedPaneID = paneID
        displayedDocumentID = document?.id
        refreshInlineBlame()
        tabBar.selectTab(id: selectedTab)
        refreshBreadcrumbs(in: focusedPane)
        if showsMediaPreview { workspaceVC.setFindBarVisible(false) }
        sourceControl?.updateContext(force: false)
        updateActiveStatusLanguage()
        window?.title = "LiteEdit — \(showingDiff ? diffTitle : document?.fileURL?.lastPathComponent ?? L10n.text("Untitled"))"
        updateToolbarTitle()
        updateInspectorSymbol(nil)
        refreshInspectorFile()
        recordTabVisit()
        if let url = document?.fileURL { explorer?.revealFile(url) }
        updateVisiblePlugins()
        if showsGitBlame { sourceControl?.updateContext(force: false) }
        if showingDiff {
            statusBar.updateCursor(line: 1, col: 1)
            workspaceVC.setFindBarVisible(false)
        } else {
            editorVC.refreshCursor()
            if workspaceVC.isFindVisible { findBar?.refreshCount() }
        }
    }

    func updateActiveStatusLanguage() {
        if showsMediaPreview, let label = mediaPreview?.statusLabel {
            statusBar.updateMedia(label)
        } else {
            let document = showingDiff ? nil : documents.activeDocument
            statusBar.updateLanguage(document?.language ?? .plainText,
                                     encoding: document?.isAssetPlaceholder == false ? "UTF-8" : "")
        }
        refreshLanguageServerBadge()
    }
}
