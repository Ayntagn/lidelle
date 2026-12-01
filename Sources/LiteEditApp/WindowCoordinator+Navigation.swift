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
    }

    func recordJump(from origin: NavigationHistory.Location?) {
        guard !traversingHistory, let destination = displayedLocation, destination != origin else { return }
        if let origin, origin.tab == destination.tab {
            navigationHistory.updateCurrent(origin)
            navigationHistory.record(destination)
        } else {
            navigationHistory.updateCurrent(destination)
        }
    }

    func navigateHistory(back: Bool) {
        if let current = displayedLocation { navigationHistory.updateCurrent(current) }
        guard let location = back ? navigationHistory.goBack() : navigationHistory.goForward() else { return }
        traversingHistory = true
        selectTab(location.tab, in: editorLayout.focusedPaneID)
        if case .document = location.tab { editorVC.restoreNavigationOffset(location.offset) }
        traversingHistory = false
    }

    func revealSidebar() {
        wantsSidebar = true
        prefersInspectorInNarrowWindow = false
        updatePanelVisibility()
    }

    func toggleSidebar() {
        if isSidebarVisible {
            wantsSidebar = false
            updatePanelVisibility()
        } else {
            revealSidebar()
        }
    }

    private var canShowTextFind: Bool {
        !showsMediaPreview && editorLayout.focusedDocumentID != nil && acceptsFindCommand
    }

    private var acceptsFindCommand: Bool {
        window?.attachedSheet == nil && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    var canShowFind: Bool {
        guard acceptsFindCommand else { return false }
        if showsMediaPreview { return mediaPreview?.canSearch == true }
        return canShowTextFind
    }

    var canShowReplace: Bool {
        canShowTextFind &&
            (editorVC.acceptsEditorCommands || (workspaceVC.isFindVisible && findBar?.showsReplacement == true))
    }

    var canNavigateFind: Bool {
        canShowTextFind && !showingDiff && findBar?.searchField.stringValue.isEmpty == false
    }

    var canToggleFindOptions: Bool { canShowTextFind }

    func showFind() {
        guard canShowFind else { return }
        if showsMediaPreview {
            mediaPreview?.focusSearch()
            return
        }
        setDiffVisible(false)
        workspaceVC.setFindBarVisible(true)
        findBar?.activate()
    }

    func showReplace() {
        guard canShowReplace else { return }
        setDiffVisible(false)
        let opening = !workspaceVC.isFindVisible
        if opening { workspaceVC.setFindBarVisible(true) }
        findBar?.toggleReplacement(forceOpen: opening)
    }

    func findNext() {
        if canNavigateFind { findBar?.navigate(backwards: false) }
    }

    func findPrevious() {
        if canNavigateFind { findBar?.navigate(backwards: true) }
    }

    func toggleFindCase() {
        guard canToggleFindOptions else { return }
        if !workspaceVC.isFindVisible { showFind() }
        findBar?.toggleCase()
    }

    func toggleFindRegex() {
        guard canToggleFindOptions else { return }
        if !workspaceVC.isFindVisible { showFind() }
        findBar?.toggleRegex()
    }

    func handleFindShortcut(_ event: NSEvent) -> Bool {
        guard workspaceVC.isFindVisible, window?.attachedSheet == nil, let findBar, findBar.hasFocus else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == [.command, .option] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f" where canShowReplace: showReplace(); return true
            case "c" where canToggleFindOptions: toggleFindCase(); return true
            case "r" where canToggleFindOptions: toggleFindRegex(); return true
            default: break
            }
        }
        return findBar.handleFieldKey(event)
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
        guard !isClosing, let w = window, let intent = floatingPickers.begin(in: w) else { return }
        if let qo = quickOpen, qo.isVisible {
            qo.dismiss()
            return
        }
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
            quickOpen?.onDismiss = { [weak self] _ in self?.scheduleFileIndexRelease() }
        }
        if !isWatchingWorkspace { workspace.refreshFileIndex() }
        else { workspace.prepareFileIndex() }
        if let quickOpen {
            quickOpen.surfaceMode = settings.glassSurfaceMode
            if floatingPickers.present(quickOpen, in: w, intent: intent) {
                fileIndexIdleTask?.cancel()
                fileIndexIdleTask = nil
            } else {
                scheduleFileIndexRelease()
            }
        }
    }

    private func scheduleFileIndexRelease() {
        fileIndexIdleTask?.cancel()
        fileIndexIdleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self else { return }
            if self.quickOpen?.isVisible != true { self.workspace.clearFileIndex() }
            self.fileIndexIdleTask = nil
        }
    }

    func showCommandPalette() {
        guard !isClosing, let parent = commandReviewWindow ?? window else { return }
        if let commandPalette, commandPalette.isVisible {
            commandPalette.dismiss()
            return
        }
        guard let intent = floatingPickers.begin(in: parent) else { return }
        let palette = commandPalette ?? QuickOpenPanel(relativeTo: parent, source: .commands(commands))
        commandPalette = palette
        palette.surfaceMode = settings.glassSurfaceMode
        floatingPickers.present(palette, in: parent, intent: intent)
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
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool = false) {
        _ = editorVC.replaceCurrent(search, with: replacement, caseSensitive: caseSensitive, regex: regex)
    }
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool = false) {
        _ = editorVC.replaceAll(search, with: replacement, caseSensitive: caseSensitive, regex: regex)
    }
    func findBarDismissed() {
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.clearOverviewFind() }
        workspaceVC.setFindBarVisible(false)
        editorVC.focus()
    }
    func findBarMatchPosition(_ text: String, caseSensitive: Bool, regex: Bool) -> (current: Int, total: Int, selection: NSRange?) {
        for pane in workspaceVC.splitContainer.panes.values where pane.id != editorLayout.focusedPaneID {
            pane.editor.clearOverviewFind()
        }
        guard !showingDiff else { return (0, 0, nil) }
        let position = editorVC.overviewFindPosition(text, caseSensitive: caseSensitive, regex: regex)
        return (position.current, position.total, position.current > 0 ? editorVC.selectedUTF16Range : nil)
    }

    // MARK: - Session persistence
}
