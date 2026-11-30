import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

extension WindowCoordinator {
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
            if languageSupport == nil { requestPlugin(.languageSupport) }
        case .information:
            refreshInspectorFile()
        case .quickHelp:
            fileDetailsTask?.cancel()
        }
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

    func logLanguageServer(_ status: String?, errors: Int, warnings: Int) {
        let message = status.map { L10n.format("LSP · %@ · %@, %@", $0, L10n.errorCount(errors), L10n.warningCount(warnings)) }
        guard languageServerActivity != message else { return }
        languageServerActivity = message
        drawerVC.log(message ?? L10n.text("LSP · Disconnected"))
    }
}
