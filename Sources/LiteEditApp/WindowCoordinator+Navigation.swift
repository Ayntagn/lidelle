import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    var selectedTab: TabID? {
        showingDiff ? .diff : documents.activeDocumentID.map(TabID.document)
    }

    var displayedLocation: NavigationHistory.Location? {
        selectedTab.map { .init(tab: $0, offset: showingDiff ? 0 : editorVC.navigationOffset) }
    }

    func recordTabVisit() {
        guard !traversingHistory else { return }
        if let tab = selectedTab, tab != navigationHistory.current?.tab {
            let offset: Int
            switch tab {
            case let .document(id): offset = editorVC.caretOffset(for: id)
            case .diff: offset = 0
            }
            navigationHistory.record(.init(tab: tab, offset: offset))
        }
        refreshHistoryButtons()
    }

    func recordJump(from origin: NavigationHistory.Location?) {
        guard !traversingHistory, let destination = displayedLocation, destination != origin else { return }
        if let origin, origin.tab == destination.tab {
            navigationHistory.updateCurrent(origin)
            navigationHistory.record(destination)
        } else {
            navigationHistory.updateCurrent(destination)
        }
        refreshHistoryButtons()
    }

    func refreshHistoryButtons() {
        tabBar.updateHistory(back: navigationHistory.canGoBack, forward: navigationHistory.canGoForward)
    }

    func navigateHistory(back: Bool) {
        if let current = displayedLocation { navigationHistory.updateCurrent(current) }
        guard let location = back ? navigationHistory.goBack() : navigationHistory.goForward() else { return }
        traversingHistory = true
        selectTab(location.tab, in: editorLayout.focusedPaneID)
        if case .document = location.tab { editorVC.restoreNavigationOffset(location.offset) }
        traversingHistory = false
        refreshHistoryButtons()
    }

    func revealSidebar() {
        sidebarItem.isCollapsed = false
    }

    func toggleSidebar() {
        if isSidebarVisible {
            let wasFocused = (window?.firstResponder as? NSView)?.isDescendant(of: sidebarHost) == true
            sidebarItem.isCollapsed = true
            if wasFocused, !showingDiff { focusEditorResponder() }
        } else {
            revealSidebar()
        }
    }

    func showFind() {
        if showsMediaPreview {
            mediaPreview?.focusSearch()
            return
        }
        setDiffVisible(false)
        workspaceVC.setFindBarVisible(true)
        findBar.activate()
    }

    func showGoToLine() {
        guard !showsMediaPreview else { return }
        setDiffVisible(false)
        let a = NSAlert()
        a.messageText = L10n.text("Go to Line")
        a.addButton(withTitle: L10n.text("Go"))
        a.addButton(withTitle: L10n.text("Cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.placeholderString = L10n.text("Line number")
        a.accessoryView = input
        a.beginSheetModal(for: window!) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn, let ln = Int(input.stringValue) else { return }
            let origin = self.displayedLocation
            self.editorVC.goToLine(ln)
            self.recordJump(from: origin)
        }
    }

    func showQuickOpen() {
        guard let w = window, w.attachedSheet == nil else { return }
        if let qo = quickOpen, qo.isVisible {
            qo.dismiss()
            return
        }
        gitBranchPicker?.dismiss()
        recentProjectsPicker?.dismiss()

        languageSupport?.dismissPicker()
        commandPalette?.dismiss()
        if quickOpen == nil {
            quickOpen = QuickOpenPanel(relativeTo: w, source: .files(workspace, open: { [weak self] url, position in
                guard let self else { return }
                guard let position else { self.openFile(url); return }
                do {
                    let origin = self.displayedLocation
                    let document = try self.openFileInPane(url, inNewTab: true)
                    if self.previewRoute(for: url)?.isTable == true {
                        try self.openEditableSource(at: url, document: document)
                    }
                    if !self.showsMediaPreview {
                        let map = TextCoordinateMap(self.documents.document(id: document.id)?.content ?? document.content)
                        let offset = map.utf16Offset(for: position)
                        self.editorVC.restoreNavigationOffset(offset)
                        self.recordJump(from: origin)
                    }
                } catch {
                    LocalizedIssue.alert(error).runModal()
                }
            }))
            quickOpen?.onDismiss = { [weak self] in
                self?.focusEditorResponder()
            }
        }
        if !isWatchingWorkspace { workspace.refreshFileIndex() }
        else { workspace.prepareFileIndex() }
        quickOpen?.surfaceMode = settings.glassSurfaceMode
        quickOpen?.present(in: w)
    }

    func showCommandPalette() {
        guard let w = window, w.attachedSheet == nil else { return }
        if let commandPalette, commandPalette.isVisible {
            commandPalette.dismiss()
            return
        }
        languageSupport?.dismissPicker()
        quickOpen?.dismiss()
        gitBranchPicker?.dismiss()
        recentProjectsPicker?.dismiss()
        let palette = commandPalette ?? QuickOpenPanel(relativeTo: w, source: .commands(commands))
        commandPalette = palette
        palette.surfaceMode = settings.glassSurfaceMode
        palette.present(in: w)
    }

    // MARK: - Store events

    func findBarNext(_ text: String, caseSensitive: Bool, regex: Bool) {
        let origin = displayedLocation
        if editorVC.findNext(text, caseSensitive: caseSensitive, regex: regex) { recordJump(from: origin) }
    }
    func findBarPrev(_ text: String, caseSensitive: Bool, regex: Bool) {
        let origin = displayedLocation
        if editorVC.findPrev(text, caseSensitive: caseSensitive, regex: regex) { recordJump(from: origin) }
    }
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool) {
        _ = editorVC.replaceCurrent(search, with: replacement, caseSensitive: caseSensitive)
    }
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool) {
        _ = editorVC.replaceAll(search, with: replacement, caseSensitive: caseSensitive)
    }
    func findBarDismissed() {
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.clearOverviewFind() }
        workspaceVC.setFindBarVisible(false)
        editorVC.focus()
    }
    func findBarMatchCount(_ text: String, caseSensitive: Bool, regex: Bool) -> Int {
        for pane in workspaceVC.splitContainer.panes.values where pane.id != editorLayout.focusedPaneID {
            pane.editor.clearOverviewFind()
        }
        return showingDiff ? 0 : editorVC.countOverviewFind(text, caseSensitive: caseSensitive, regex: regex)
    }

    // MARK: - Session persistence
}
