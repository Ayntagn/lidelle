import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
    func toggleInspector() {
        setInspectorVisible(!isInspectorVisible)
        startLanguageServerForVisibleOutline()
    }
    func toggleUtilityDrawer() { setDrawerVisible(!isDrawerVisible) }

    func showDiagnostics() {
        drawerVC.showDiagnostics()
        setDrawerVisible(true)
    }

    func setInspectorVisible(_ visible: Bool) {
        wantsInspector = visible
        if visible { prefersInspectorInNarrowWindow = true }
        updatePanelVisibility()
    }

    func setDrawerVisible(_ visible: Bool) {
        wantsDrawer = visible
        updatePanelVisibility()
    }

    func recordManualPanelVisibility(_ item: NSSplitViewItem) {
        guard !applyingPanelVisibility, window?.inLiveResize != true,
              let event = NSApp.currentEvent, event.window === window,
              [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else { return }
        let visible = !item.isCollapsed
        if item === sidebarItem {
            wantsSidebar = visible
            if visible { prefersInspectorInNarrowWindow = false }
        } else if item === inspectorItem {
            wantsInspector = visible
            if visible { prefersInspectorInNarrowWindow = true }
            startLanguageServerForVisibleOutline()
        } else {
            wantsDrawer = visible
        }
        if !visible, let window, FieldEditorFocus.control(in: window)?.isDescendant(of: item.viewController.view) == true {
            focusEditorResponder()
        }
    }

    // Use the same policy for explicit toggles, native resizing, and editor split changes.
    func updatePanelVisibility(for proposedSize: NSSize? = nil, expanding: Bool = true) {
        guard let window, let workspaceVC, let sidebarItem, let inspectorItem, let centerItem,
              !applyingPanelVisibility else { return }
        applyingPanelVisibility = true
        defer { applyingPanelVisibility = false }
        // During windowWillResize, use the proposal for panel fit and preserve the
        // current frame until AppKit applies the requested resize.
        let savedFrame = window.frame
        let size = proposedSize ?? savedFrame.size
        let divider = splitController.splitView.dividerThickness
        let chromeWidth = max(0, savedFrame.width - window.contentLayoutRect.width)
        let available = size.width - chromeWidth - centerItem.minimumThickness
        let leftWidth = sidebarItem.minimumThickness + divider
        let rightWidth = inspectorItem.minimumThickness + divider
        if available >= leftWidth + rightWidth { prefersInspectorInNarrowWindow = false }
        let rightFirst = prefersInspectorInNarrowWindow && wantsInspector && available >= rightWidth
        let sidebar = wantsSidebar && available >= leftWidth + (rightFirst ? rightWidth : 0)
        let inspector = wantsInspector && available >= rightWidth + (sidebar ? leftWidth : 0)
        let drawerItem = workspaceVC.drawerItem
        let contentHeight = size.height - contentChromeHeight(in: window)
        let drawer = wantsDrawer && contentHeight >= workspaceVC.minimumEditorHeight
            + workspaceVC.drawerDividerThickness + drawerItem.minimumThickness
        let items = [(sidebarItem, sidebar), (inspectorItem, inspector), (drawerItem, drawer)]
        let responder = FieldEditorFocus.control(in: window)
        var restoreFocus = false
        for (item, visible) in items where !visible && !item.isCollapsed {
            restoreFocus = restoreFocus || responder?.isDescendant(of: item.viewController.view) == true
            item.isCollapsed = true
            restoreWindowFrame(savedFrame, in: window)
        }
        if expanding {
            if sidebar && sidebarItem.isCollapsed {
                restoreSidePanel(sidebarItem, beside: inspectorItem, available: available, divider: divider,
                                 in: window, preserving: savedFrame)
            }
            if inspector && inspectorItem.isCollapsed {
                restoreSidePanel(inspectorItem, beside: sidebarItem, available: available, divider: divider,
                                 in: window, preserving: savedFrame)
            }
            if drawer && drawerItem.isCollapsed {
                drawerItem.isCollapsed = false
                restoreWindowFrame(savedFrame, in: window)
            }
        }
        if restoreFocus { focusEditorResponder() }
    }

    private func restoreSidePanel(_ item: NSSplitViewItem, beside sibling: NSSplitViewItem,
                                  available: CGFloat, divider: CGFloat, in window: NSWindow,
                                  preserving savedFrame: NSRect) {
        let split = splitController.splitView
        let minimum = item.minimumThickness
        let maximum = item.maximumThickness
        let siblingMaximum = sibling.maximumThickness
        var room = available - divider

        // AppKit can grow the window to restore an item's previous width. Bound both
        // sides during restoration so their widths and dividers leave room for the editor.
        if !sibling.isCollapsed {
            sibling.maximumThickness = min(siblingMaximum, room - divider - minimum)
            split.layoutSubtreeIfNeeded()
            let siblingWidth = min(sibling.maximumThickness,
                                   max(sibling.minimumThickness, sibling.viewController.view.frame.width))
            room -= siblingWidth + divider
        }
        item.maximumThickness = min(maximum, max(minimum, room))
        if item === inspectorItem, !hasOpenedInspector {
            hasOpenedInspector = true
            item.minimumThickness = min(260, item.maximumThickness)
        }
        item.isCollapsed = false
        restoreWindowFrame(savedFrame, in: window)
        split.layoutSubtreeIfNeeded()
        item.minimumThickness = minimum
        item.maximumThickness = maximum
        sibling.maximumThickness = siblingMaximum
    }

    private func restoreWindowFrame(_ frame: NSRect, in window: NSWindow) {
        // AppKit can resize the window even with the fixed-split collapse behavior.
        guard window.frame != frame else { return }
        window.setFrame(frame, display: false)
        splitController.splitView.adjustSubviews()
        splitController.view.layoutSubtreeIfNeeded()
    }

    func contentChromeHeight(in window: NSWindow) -> CGFloat {
        let contentHeight = window.contentLayoutRect.height
        return contentHeight > 0 ? max(0, window.frame.height - contentHeight) : 0
    }

    func showSettings() {
        let controller = settingsWindow ?? SettingsWindowController(settings: settings, themeManager: themeManager,
                                                                    themeCatalog: themeCatalog, workspaceWindow: window,
                                                                    pluginModules: Set(modules.descriptors.compactMap { ModuleID(rawValue: $0.id) }
                                                                        + (modules.descriptor(for: ModuleID.mediaPreview.rawValue) == nil ? [] : [.markdownPreview])))
        settingsWindow = controller
        controller.showStartupThemeErrors(startupThemeErrors)
        startupThemeErrors.removeAll()
        controller.showWindow(nil)
    }

    func loadCustomThemes() {
        let catalog = themeCatalog
        Task { [weak self] in
            let errors = await Task.detached(priority: .utility) { catalog.reload() }.value
            guard let self else { return }
            self.themeManager.refresh()
            if let settingsWindow = self.settingsWindow {
                settingsWindow.refresh()
                settingsWindow.showStartupThemeErrors(errors)
            } else {
                self.startupThemeErrors = errors
            }
        }
    }

    func applyAppearance() {
        let appearance = settings.appearanceMode.appKitAppearance
        NSApp.appearance = appearance
        window?.appearance = appearance
        toolbarController?.refreshAppearance()
    }

    func applySurfaceAppearance() {
        let opaqueChrome = settings.glassSurfaceMode == .opaqueEditor
            || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let chrome: NSColor = opaqueChrome ? .windowBackgroundColor : .clear
        sidebarHost.fillColor = chrome
        if inspectorVC.isViewLoaded || opaqueChrome {
            (inspectorVC.view as? AppearanceBackgroundView)?.fillColor = chrome
        }
        window?.titlebarAppearsTransparent = opaqueChrome
        let translucent = themeManager.usesTranslucentEditor
        if let window, window.isOpaque == translucent {
            window.isOpaque = !translucent
            window.backgroundColor = translucent ? .clear : .windowBackgroundColor
            window.invalidateShadow()
        }
        workspaceVC.refreshAppearance()
        quickOpen?.surfaceMode = settings.glassSurfaceMode
        commandPalette?.surfaceMode = settings.glassSurfaceMode
        gitBranchPicker?.surfaceMode = settings.glassSurfaceMode
        recentProjectsPicker?.surfaceMode = settings.glassSurfaceMode
        recentTabSwitcher?.surfaceMode = themeManager.surfaceMode
        languageSupport?.updatePickerSurface()
        settingsWindow?.refresh()
    }

    func updateToolbarTitle() {
        let title = workspace.rootURL?.lastPathComponent
            ?? (showingDiff ? diffTitle : documents.activeDocument.map(documentTitle))
            ?? "LiteEdit"
        toolbarController.updateTitle(title, branch: branch)
        toolbarController.refresh()
        refreshSplitButton()
    }

    func refreshInspector() {
        languageSupport?.refreshInspector()
        guard isInspectorVisible else {
            fileDetailsTask?.cancel()
            return
        }
        switch inspectorVC.section {
        case .navigation:
            fileDetailsTask?.cancel()
            if let outline = pluginViews.controller(in: .inspector(PanelID("outline")), for: editorLayout) {
                inspectorVC.setOutline(outline)
            }
        case .information:
            refreshInspectorFile()
        case .quickHelp:
            fileDetailsTask?.cancel()
        }
    }

    func inspectorSectionChanged(_ section: InspectorViewController.Section) {
        refreshInspector()
        if section == .navigation { startLanguageServerForVisibleOutline() }
    }

    private func startLanguageServerForVisibleOutline() {
        guard isInspectorVisible, inspectorVC.section == .navigation, !restoringLayout, !delayingPluginDemand else { return }
        commands.execute(.startLanguageServer)
    }

    func refreshInspectorFile(after delay: Duration = .zero) {
        fileDetailsTask?.cancel()
        guard isInspectorVisible, inspectorVC.section == .information else { return }
        let document = showingDiff ? nil : documents.activeDocument
        if delay == .zero { inspectorVC.setDocument(document, settings: editorVC.textSettings) }
        guard let document else { return }
        fileDetailsTask = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            let endings = await Task.detached(priority: .utility) {
                InspectorViewController.lineEndings(in: document.content)
            }.value
            guard let self, !Task.isCancelled,
                  self.documents.activeDocumentID == document.id,
                  self.documents.activeDocument?.revision == document.revision else { return }
            self.inspectorVC.setLineEndings(endings, for: document.id)
        }
    }

    func updateBranch(_ name: String?) {
        if name != branch {
            drawerVC.log(name.map { "Git · \($0)" } ?? "Git · Repository disconnected")
        }
        branch = name
        statusBar.updateBranch(name)
        updateToolbarTitle()
    }

    private var activeLanguageServerName: String? {
        guard settings.lspStartupMode != .disabled, modules.isEnabled(id: ModuleID.languageSupport.rawValue),
              !showingDiff, !showsMediaPreview, let document = documents.activeDocument else { return nil }
        return Builtins.languageServerName(for: document, settings: settings)
    }

    var languageServerBadgeTitle: String? {
        guard let name = activeLanguageServerName else { return nil }
        return languageSupport?.activeLanguageServerStatus ?? L10n.format("%@ · Standby", name)
    }

    func refreshLanguageServerBadge() {
        statusBar.updateLanguageServerBadge(languageServerBadgeTitle)
    }

    func showLanguageServerActions(from button: NSButton) {
        guard let menu = makeLanguageServerMenu() else {
            commands.execute(.startLanguageServer)
            return
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    func makeLanguageServerMenu() -> NSMenu? {
        guard canStopLanguageServer, let name = activeLanguageServerName else { return nil }
        let menu = NSMenu()
        menu.addItem(WorkspaceMenuItem(title: L10n.format("Stop %@", name)) { [weak self] in
            self?.commands.execute(.stopLanguageServer)
        })
        menu.addItem(WorkspaceMenuItem(title: L10n.format("Restart %@", name)) { [weak self] in
            self?.runLanguageCommand(.restartLanguageServer)
        })
        menu.addItem(WorkspaceMenuItem(title: L10n.text("Show Diagnostics")) { [weak self] in
            self?.showDiagnostics()
        })
        let mode = NSMenuItem(title: L10n.text("Startup Mode"), action: nil, keyEquivalent: "")
        let modes = NSMenu()
        for startup in LSPStartupMode.allCases {
            let item = WorkspaceMenuItem(title: L10n.text(startup.title)) { [weak self] in
                self?.settings.lspStartupMode = startup
            }
            item.state = settings.lspStartupMode == startup ? .on : .off
            modes.addItem(item)
        }
        mode.submenu = modes
        menu.addItem(mode)
        return menu
    }

    func logLanguageServer(_ status: String?, errors: Int, warnings: Int) {
        let message = status.map { L10n.format("LSP · %@ · %@, %@", $0, L10n.errorCount(errors), L10n.warningCount(warnings)) }
        guard languageServerActivity != message else { return }
        languageServerActivity = message
        drawerVC.log(message ?? L10n.text("LSP · Disconnected"))
    }
}
