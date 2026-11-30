import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditGit
import LiteEditLSP

final class WindowCoordinator: NSWindowController,
    EditorViewControllerDelegate,
    TabBarViewDelegate,
    SidebarDelegate,
    FindBarDelegate
{
    private let splitController = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private var inspectorItem: NSSplitViewItem!
    private var workspaceVC: WorkspaceViewController!
    private let inspectorVC = InspectorViewController()
    private let drawerVC = BottomDrawerViewController()
    private var toolbarController: WindowToolbarController!
    private var splitObservations: [NSKeyValueObservation] = []
    private var hasOpenedInspector = false
    private var sidebarVC: SidebarViewController!
    private var sidebarHost: SidebarPanelHost!
    private var markdownPreviewController: MarkdownPreviewViewController?
    private var tabBar: TabBarView!
    private var findBar: FindBarView!
    private var editorVC: EditorViewController!
    private var statusBar: StatusBarView!

    private var quickOpen: QuickOpenPanel?
    private var keyMonitor: Any?
    private var searchNavigationTask: Task<Void, Never>?
    private var languageActivationTask: Task<Void, Never>?
    private weak var languageSupport: LanguageSupportModule?
    private weak var sourceControl: SourceControlModule?
    private weak var markdownPreview: MarkdownPreviewModule?
    private var settingsWindow: SettingsWindowController?
    private var blameTask: Task<Void, Never>?
    private(set) var showsGitBlame = false
    private var terminating = false
    private var prefersGoWorkspace = false

    private let documents: DocumentStore
    private let workspace: WorkspaceService
    private let commands: CommandRegistry
    private let panels = PanelRegistry()
    let modules: ModuleRegistry
    let settings: ModuleSettingsStore
    private let sessions = SessionStore()
    private var fileDetailsTask: Task<Void, Never>?
    private var branchTask: Task<Void, Never>?
    private var branch: String?
    private var branchDirectory: URL?
    private var requestedPanel = SidebarPanel.explorer
    private var currentPanel = SidebarPanel.explorer
    private var diffViewer: DiffViewerViewController?
    private var diffTitle = ""
    private var showingDiff = false
    private(set) var navigationHistory = NavigationHistory()
    private var traversingHistory = false
    private var languageServerActivity: String?
    var activeEditor: EditorViewController { editorVC }

    init(commands: CommandRegistry, defaults: UserDefaults = .standard) {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        w.minSize = NSSize(width: 640, height: 420)
        w.title = "LiteEdit"
        w.titleVisibility = .hidden
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        if !w.setFrameUsingName("MainWindow") { w.center() }
        w.setFrameAutosaveName("MainWindow")
        w.backgroundColor = .windowBackgroundColor

        let events = EventBus()
        documents = DocumentStore(events: events)
        workspace = WorkspaceService(events: events)
        self.commands = commands
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        self.settings = settings
        modules = ModuleRegistry(context: ModuleContext(
            workspace: workspace, documents: documents, commands: commands,
            panels: panels, events: events), settings: settings)
        super.init(window: w)
        applyAppearance()
        buildUI(events: events)
        installSidebarModules()
        events.subscribe { [weak self] event in self?.handle(event) }
        newDocument()
        installKeyMonitor()
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: w)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if let settingsWindow = self.settingsWindow?.window, event.window === settingsWindow { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers == "p" {
                self.commands.execute(.quickOpen)
                return nil
            }
            return event
        }
    }

    // MARK: - UI setup

    private func buildUI(events: EventBus) {
        sidebarVC = SidebarViewController(workspace: workspace)
        sidebarVC.sidebarDelegate = self
        sidebarVC.onNewFile = { [weak self] in self?.newDocument() }
        sidebarHost = SidebarPanelHost()
        sidebarHost.onSelect = { [weak self] panel in self?.commands.execute(panel.command) }
        sidebarHost.show(.explorer, view: sidebarVC.view)
        updateSidebarAvailability()

        editorVC = EditorViewController(documents: documents, events: events)
        editorVC.delegate = self
        updateDefinitionClick()

        workspaceVC = WorkspaceViewController(editor: editorVC, drawer: drawerVC, workspace: workspace)
        workspaceVC.breadcrumbs.onOpenFile = { [weak self] in self?.openFile($0) }
        workspaceVC.breadcrumbs.onNavigate = { [weak self] in self?.openLanguageLocation($0) }
        tabBar = workspaceVC.tabBar
        tabBar.delegate = self
        tabBar.onBack = { [weak self] in self?.navigateHistory(back: true) }
        tabBar.onForward = { [weak self] in self?.navigateHistory(back: false) }
        tabBar.onToggleSplit = { [weak self] in self?.toggleEditorSplit() }
        findBar = workspaceVC.findBar
        findBar.delegate = self
        statusBar = workspaceVC.statusBar
        statusBar.onShowSourceControl = { [weak self] in self?.showSourceControl() }
        statusBar.onToggleDrawer = { [weak self] in self?.toggleUtilityDrawer() }
        statusBar.onShowDiagnostics = { [weak self] in self?.showDiagnostics() }
        drawerVC.onClose = { [weak self] in self?.setDrawerVisible(false) }
        drawerVC.onNavigate = { [weak self] in self?.openLanguageLocation($0) }
        inspectorVC.onSectionChange = { [weak self] _ in self?.refreshInspector() }
        inspectorVC.onShowReferences = { [weak self] offset in
            self?.runLanguageCommand(.findReferences, offset: offset)
        }
        inspectorVC.onLanguageChange = { [weak self] language in
            guard let self, !self.showingDiff, let id = self.documents.activeDocumentID else { return }
            self.documents.setLanguage(language, for: id)
        }
        inspectorVC.onTextSettingsChange = { [weak self] settings in
            guard let self, !self.showingDiff else { return }
            self.editorVC.setTextSettings(settings)
        }

        let navigator = NSViewController()
        navigator.view = sidebarHost
        sidebarItem = NSSplitViewItem(sidebarWithViewController: navigator)
        sidebarItem.minimumThickness = 240
        sidebarItem.maximumThickness = 360
        sidebarItem.preferredThicknessFraction = 240.0 / 1100
        sidebarItem.holdingPriority = .defaultHigh
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

        let centerItem = NSSplitViewItem(viewController: workspaceVC)
        centerItem.minimumThickness = 320
        if #available(macOS 26.0, *) { centerItem.automaticallyAdjustsSafeAreaInsets = true }
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorVC)
        inspectorItem.minimumThickness = 220
        inspectorItem.maximumThickness = 360
        inspectorItem.preferredThicknessFraction = 260.0 / 1100
        inspectorItem.holdingPriority = .defaultHigh
        inspectorItem.canCollapse = true
        inspectorItem.allowsFullHeightLayout = true
        inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspectorItem.isCollapsed = true

        let split = splitController.splitView
        split.isVertical = true
        split.dividerStyle = .thin
        splitController.addSplitViewItem(sidebarItem)
        splitController.addSplitViewItem(centerItem)
        splitController.addSplitViewItem(inspectorItem)
        window?.contentViewController = splitController
        toolbarController = WindowToolbarController(splitView: split, coordinator: self)
        window?.toolbar = toolbarController.toolbar
        splitObservations = [sidebarItem, inspectorItem, workspaceVC.drawerItem].map { item in
            item.observe(\.isCollapsed, options: [.new]) { [weak self] item, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.toolbarController.refresh()
                    if item === self.inspectorItem { self.refreshInspector() }
                    if item === self.workspaceVC.drawerItem { self.statusBar.setDrawerVisible(self.isDrawerVisible) }
                }
            }
        }

        splitController.view.layoutSubtreeIfNeeded()
        sidebarItem.minimumThickness = 200
        toolbarController.refresh()
        statusBar.setDrawerVisible(isDrawerVisible)
    }

    private func installSidebarModules() {
        let explorer = sidebarVC!
        panels.register(PanelDescriptor(id: SidebarPanel.explorer.id, placement: .sidebar,
                                       title: SidebarPanel.explorer.title, icon: SidebarPanel.explorer.symbol) {
            explorer
        })
        modules.register(id: SearchModule.panel.id.rawValue) { [weak self] in
            SearchModule { [weak self] url, line, range in self?.openSearchMatch(url, line: line, range: range) }
        }
        modules.register(id: SourceControlModule.panel.id.rawValue) { [weak self] in
            let module = SourceControlModule(
                presentDiff: { [weak self] title, viewer in self?.presentDiff(title, viewer: viewer) },
                dismissDiff: { [weak self] viewer in self?.dismissDiff(viewer) },
                toggleBlame: { [weak self] in self?.toggleGitBlame() },
                updateBranch: { [weak self] directory, name in
                    guard let self, self.branchDirectory == directory else { return }
                    self.branchTask?.cancel()
                    self.setBranch(name)
                })
            self?.sourceControl = module
            return module
        }
        modules.register(id: MarkdownPreviewModule.moduleID) { [weak self] in
            let module = MarkdownPreviewModule { [weak self] view in self?.presentMarkdownPreview(view) }
            self?.markdownPreview = module
            return module
        }
        let editor = editorVC!
        let settings = self.settings
        modules.register(id: ModuleID.languageSupport.rawValue) { [weak self, weak window] in
            let module = LanguageSupportModule(
                editor: editor, window: window, settings: settings,
                isEditorVisible: { [weak self] in self?.showingDiff == false },
                prefersWorkspaceRoot: { [weak self] in self?.prefersGoWorkspace == true },
                navigate: { [weak self] in self?.openLanguageLocation($0) },
                revealPanel: { [weak self] in self?.showLanguagePanel() },
                isPanelVisible: { [weak self] in
                    guard let self else { return false }
                    return self.isInspectorVisible && self.inspectorVC.section == .navigation
                },
                isSymbolInspectorVisible: { [weak self] in
                    guard let self else { return false }
                    return self.isInspectorVisible && self.inspectorVC.section == .quickHelp
                },
                updateSymbol: { [weak self] in self?.inspectorVC.setSymbol($0) },
                updateDocumentSymbols: { [weak self] document, symbols in
                    guard let self, !self.showingDiff else { return }
                    if let document {
                        self.workspaceVC.breadcrumbs.updateSymbols(symbols, for: document,
                                                                    offset: editor.selectedUTF16Range.location)
                    } else {
                        self.workspaceVC.breadcrumbs.clearSymbols()
                    }
                },
                updateDiagnostics: { [weak self] status, rows, errors, warnings in
                    self?.statusBar.updateLanguageServer(status, errors: errors, warnings: warnings)
                    self?.drawerVC.update(rows, errors: errors, warnings: warnings)
                    self?.logLanguageServer(status, errors: errors, warnings: warnings)
                },
                dismissFilePicker: { [weak self] in
                    if let picker = self?.quickOpen, picker.isVisible { picker.dismiss() }
                })
            self?.languageSupport = module
            return module
        }
        for panel in SidebarPanel.allCases {
            commands.register(CommandDescriptor(id: panel.command, title: panel.title, shortcut: panel.shortcut)) { [weak self] in
                self?.showSidebarPanel(panel)
            }
        }
    }

    func runGitCommand(_ command: CommandID) {
        showSidebarPanel(.sourceControl, command: command)
    }

    func runLanguageCommand(_ command: CommandID, offset: Int? = nil) {
        guard !terminating, settings.isEnabled(.languageSupport) else { return }
        let id = ModuleID.languageSupport.rawValue
        let source = documents.activeDocument
        Task { [weak self] in
            guard let self, !self.terminating else { return }
            do {
                try await self.modules.activate(id: id)
                guard !self.terminating, self.settings.isEnabled(.languageSupport) else { return }
                if command.requiresGoSource, self.prefersGoWorkspace, self.canUseGoSourceEditor {
                    self.prefersGoWorkspace = false
                    self.languageSupport?.scheduleContextUpdate()
                }
                if let offset {
                    guard self.documents.activeDocumentID == source?.id,
                          self.documents.activeDocument?.revision == source?.revision else { return }
                    self.languageSupport?.run(command, offset: offset)
                } else {
                    self.commands.execute(command)
                }
            } catch is CancellationError {
                return
            } catch ModuleRegistry.ActivationError.disabled {
                return
            } catch {
                if let window = self.window { NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil) }
            }
        }
    }

    var canUseGoSourceEditor: Bool {
        !showingDiff && documents.activeDocument?.language == .go &&
            documents.activeDocument?.fileURL != nil && window?.attachedSheet == nil
    }

    var editorHasFocus: Bool {
        guard let firstResponder = window?.firstResponder as? NSView else { return false }
        return firstResponder.isDescendant(of: editorVC.view)
    }

    private func activateLanguageForContext() {
        let id = ModuleID.languageSupport.rawValue
        guard !terminating, settings.isEnabled(.languageSupport), !modules.isActive(id: id) else { return }
        languageActivationTask?.cancel()
        let file = documents.activeDocument?.fileURL
        let root = workspace.rootURL
        let preferWorkspace = prefersGoWorkspace
        let isGoDocument = documents.activeDocument.map(LanguageServerManager.supports) == true
        guard root != nil || isGoDocument else { return }
        languageActivationTask = Task { [weak self] in
            let goRoot = await Task.detached(priority: .userInitiated) {
                LanguageSupportModule.workspaceRoot(file: file, folder: root, preferWorkspace: preferWorkspace)
            }.value
            guard goRoot != nil, !Task.isCancelled, let self, !self.terminating else { return }
            try? await self.modules.activate(id: id)
        }
    }

    private func showLanguagePanel() {
        attachOutline()
        inspectorVC.show(.navigation)
        setInspectorVisible(true)
    }

    private func attachOutline() {
        let descriptor = panels.descriptors.first { $0.id == LanguageSupportModule.panelID }
        inspectorVC.setOutline(descriptor?.makeView() as? OutlineViewController)
    }

    var isSidebarVisible: Bool { !sidebarItem.isCollapsed }
    var isInspectorVisible: Bool { !inspectorItem.isCollapsed }
    var isDrawerVisible: Bool { !workspaceVC.drawerItem.isCollapsed }

    func toggleInspector() { setInspectorVisible(!isInspectorVisible) }
    func toggleUtilityDrawer() { setDrawerVisible(!isDrawerVisible) }
    func showDiagnostics() {
        drawerVC.showDiagnostics()
        setDrawerVisible(true)
    }

    func showSourceControl() { showSidebarPanel(.sourceControl) }

    private func setInspectorVisible(_ visible: Bool) {
        guard isInspectorVisible != visible else { return }
        let wasFocused = !visible && (window?.firstResponder as? NSView)?.isDescendant(of: inspectorVC.view) == true
        if visible, !hasOpenedInspector {
            hasOpenedInspector = true
            // A collapsed item has no previous width for AppKit to restore.
            inspectorItem.minimumThickness = 260
            inspectorItem.isCollapsed = false
            splitController.view.layoutSubtreeIfNeeded()
            inspectorItem.minimumThickness = 220
        } else {
            inspectorItem.isCollapsed = !visible
        }
        if wasFocused, !showingDiff { editorVC.focus() }
    }

    private func setDrawerVisible(_ visible: Bool) {
        guard isDrawerVisible != visible else { return }
        let wasFocused = !visible && (window?.firstResponder as? NSView)?.isDescendant(of: drawerVC.view) == true
        workspaceVC.setDrawerVisible(visible)
        if wasFocused, !showingDiff { editorVC.focus() }
    }

    private func refreshInspector() {
        languageSupport?.refreshSymbolInspection()
        guard isInspectorVisible else {
            fileDetailsTask?.cancel()
            return
        }
        switch inspectorVC.section {
        case .navigation:
            fileDetailsTask?.cancel()
            attachOutline()
            languageSupport?.refreshOutline()
        case .information:
            refreshInspectorFile()
        case .quickHelp:
            fileDetailsTask?.cancel()
        }
    }

    private func refreshInspectorFile(after delay: Duration = .zero) {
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

    private func openLanguageLocation(_ location: LSPLocation) {
        guard let url = LSPFileURI.decode(location.uri) else { return }
        let origin = displayedLocation
        do {
            let document: Document
            let uri = LSPFileURI.encode(url)
            if let open = documents.documents.first(where: { $0.fileURL.map(LSPFileURI.encode) == uri }) {
                documents.selectDocument(id: open.id)
                document = open
            } else {
                document = try documents.openFile(url: url, inNewTab: true)
            }
            setDiffVisible(false)
            RecentItems.addFile(url)
            if let range = location.range.utf16Range(in: document.content) {
                if editorVC.selectUTF16Range(range) { recordJump(from: origin) }
            }
        } catch {
            if let window { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    func prepareForTermination() async {
        terminating = true
        languageActivationTask?.cancel()
        let language = languageSupport
        modules.deactivate(id: ModuleID.languageSupport.rawValue)
        await languageActivationTask?.value
        await language?.waitForShutdown()
    }

    private func showSidebarPanel(_ panel: SidebarPanel, command: CommandID? = nil) {
        guard panel.module.map(settings.isEnabled) ?? true else { return }
        requestedPanel = panel
        revealSidebar()
        if panel == .explorer {
            showRegisteredPanel(panel)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.modules.activate(id: panel.id.rawValue)
                guard panel.module.map(self.settings.isEnabled) ?? true else { return }
                if self.requestedPanel == panel { self.showRegisteredPanel(panel) }
                if let command { self.commands.execute(command) }
            } catch ModuleRegistry.ActivationError.disabled {
                return
            } catch is CancellationError {
                return
            } catch {
                guard self.requestedPanel == panel else { return }
                self.requestedPanel = self.currentPanel
                self.showRegisteredPanel(self.currentPanel)
                if let window = self.window { NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil) }
            }
        }
    }

    private func showRegisteredPanel(_ panel: SidebarPanel) {
        guard let descriptor = panels.descriptors.first(where: { $0.id == panel.id }),
              let controller = descriptor.makeView() as? NSViewController else { return }
        currentPanel = panel
        sidebarHost.show(panel, view: controller.view)
        (controller as? ProjectSearchViewController)?.focusSearch()
    }

    func deactivateSidebarModules() {
        blameTask?.cancel()
        modules.deactivate(id: SearchModule.panel.id.rawValue)
        modules.deactivate(id: SourceControlModule.panel.id.rawValue)
        modules.deactivate(id: MarkdownPreviewModule.moduleID)
        showRegisteredPanel(.explorer)
    }

    // MARK: - Settings and source panels

    func showSettings() {
        let controller = settingsWindow ?? SettingsWindowController(settings: settings)
        settingsWindow = controller
        controller.showWindow(nil)
    }

    private func updateSidebarAvailability() {
        for panel in SidebarPanel.allCases {
            sidebarHost.setEnabled(panel.module.map(settings.isEnabled) ?? true, for: panel)
        }
    }

    private func handleSettingsChange(_ change: ModuleSettingsStore.Change) {
        settingsWindow?.refresh()
        if change == .appearanceMode { applyAppearance() }
        guard case let .enabled(module, enabled) = change else { return }
        updateSidebarAvailability()
        if module == .sourceControl {
            refreshBranch()
        }
        defer { refreshSplitButton() }
        if module == .languageSupport { updateDefinitionClick() }
        if !enabled {
            if requestedPanel.module == module { requestedPanel = .explorer }
            if currentPanel.module == module { showRegisteredPanel(.explorer) }
            if module == .sourceControl {
                showsGitBlame = false
                refreshGitBlame()
            }
            if module == .languageSupport {
                languageActivationTask?.cancel()
                inspectorVC.setOutline(nil)
                inspectorVC.setSymbol(nil)
            }
        } else if module == .languageSupport {
            activateLanguageForContext()
        }
    }

    private func applyAppearance() {
        let appearance = settings.appearanceMode.appKitAppearance
        NSApp.appearance = appearance
        window?.appearance = appearance
        toolbarController?.refreshAppearance()
    }

    private func updateToolbarTitle() {
        let title = workspace.rootURL?.lastPathComponent
            ?? (showingDiff ? diffTitle : documents.activeDocument?.displayName)
            ?? "LiteEdit"
        toolbarController.updateTitle(title, branch: branch)
        toolbarController.refresh()
        refreshSplitButton()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        refreshBranch()
    }

    private func setBranch(_ name: String?) {
        if name != branch {
            drawerVC.log(name.map { "Git · \($0)" } ?? "Git · Repository disconnected")
        }
        branch = name
        statusBar.updateBranch(name)
        updateToolbarTitle()
    }

    private func logLanguageServer(_ status: String?, errors: Int, warnings: Int) {
        let message = status.map { "LSP · \($0) · \(errors) errors, \(warnings) warnings" }
        guard languageServerActivity != message else { return }
        languageServerActivity = message
        drawerVC.log(message ?? "LSP · Disconnected")
    }

    private func refreshBranch(force: Bool = true) {
        let directory = workspace.rootURL ?? documents.activeDocument?.fileURL?.deletingLastPathComponent()
        guard force || directory != branchDirectory else { return }
        branchTask?.cancel()
        if directory != branchDirectory { setBranch(nil) }
        branchDirectory = directory
        guard settings.isEnabled(.sourceControl), let directory else {
            setBranch(nil)
            return
        }
        branchTask = Task { [weak self] in
            let name: String?
            do {
                if let repository = try await GitRepository.discover(at: directory) {
                    name = try await repository.currentBranch() ?? "Detached HEAD"
                } else {
                    name = nil
                }
            } catch {
                name = nil
            }
            guard let self, !Task.isCancelled, self.branchDirectory == directory else { return }
            self.setBranch(name)
        }
    }

    private func refreshBreadcrumbs() {
        let bar = workspaceVC.breadcrumbs
        if showingDiff {
            bar.showDiff(diffTitle)
        } else {
            let document = documents.activeDocument
            bar.showDocument(document)
            if let document, let symbols = languageSupport?.documentSymbols(for: document) {
                bar.updateSymbols(symbols, for: document, offset: editorVC.selectedUTF16Range.location)
            }
        }
    }

    private func updateDefinitionClick() {
        editorVC.onDefinitionClick = settings.isEnabled(.languageSupport) ? { [weak self] offset in
            self?.runLanguageCommand(.goToDefinition, offset: offset)
        } : nil
    }

    var canToggleMarkdownPreview: Bool {
        settings.isEnabled(.markdownPreview) && !showingDiff &&
            documents.activeDocument.map(MarkdownPreviewModule.supports) == true
    }

    var showsMarkdownPreview: Bool { !showingDiff && markdownPreviewController != nil }

    private func refreshSplitButton() {
        if showingDiff, let diffViewer {
            tabBar.updateSplit(label: diffViewer.isSideBySide ? "Show Unified Diff" : "Show Side-by-Side Diff",
                               active: diffViewer.isSideBySide)
        } else {
            let label = showsMarkdownPreview ? "Hide Markdown Preview (⌘⇧V)" : "Show Markdown Preview (⌘⇧V)"
            tabBar.updateSplit(label: canToggleMarkdownPreview ? label : nil, active: showsMarkdownPreview)
        }
    }

    private func toggleEditorSplit() {
        if showingDiff { diffViewer?.toggleLayout() }
        else { toggleMarkdownPreview() }
    }

    func toggleMarkdownPreview() {
        guard canToggleMarkdownPreview else { return }
        let documentID = documents.activeDocumentID
        Task { [weak self] in
            guard let self else { return }
            try? await self.modules.activate(id: MarkdownPreviewModule.moduleID)
            guard self.canToggleMarkdownPreview, self.documents.activeDocumentID == documentID else { return }
            self.markdownPreview?.togglePreview()
        }
    }

    private func presentMarkdownPreview(_ preview: MarkdownPreviewViewController?) {
        guard markdownPreviewController !== preview else { return }
        var previewHadFocus = false
        if let old = markdownPreviewController?.view {
            previewHadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: old) == true
        }
        markdownPreviewController = preview
        workspaceVC.setMarkdownPreview(preview)
        refreshSplitButton()
        if previewHadFocus, !showingDiff { editorVC.focus() }
    }

    var canToggleGitBlame: Bool {
        settings.isEnabled(.sourceControl) && !showingDiff && documents.activeDocument?.fileURL != nil
    }

    func toggleGitBlame() {
        guard showsGitBlame || canToggleGitBlame else { return }
        showsGitBlame.toggle()
        toolbarController.refresh()
        refreshGitBlame(reportFailure: showsGitBlame)
    }

    private func refreshGitBlame(after delay: Duration = .zero, reportFailure: Bool = false) {
        blameTask?.cancel()
        guard showsGitBlame, settings.isEnabled(.sourceControl),
              let document = documents.activeDocument, let url = document.fileURL else {
            editorVC.setBlameAnnotations([:], visible: false)
            return
        }
        editorVC.setBlameAnnotations([:], visible: true)
        blameTask = Task { [weak self] in
            guard let self else { return }
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                try await self.modules.activate(id: ModuleID.sourceControl.rawValue)
                try Task.checkCancellation()
                guard let module = self.sourceControl else { return }
                let lines = try await module.blame(fileURL: url, contents: document.content)
                try Task.checkCancellation()
                let byLine = Dictionary(lines.map { ($0.lineNumber, $0) }, uniquingKeysWith: { _, line in line })
                let labels = byLine.mapValues {
                    $0.isUncommitted ? "Uncommitted" : "\($0.shortHash) · \($0.author)"
                }
                self.editorVC.setBlameAnnotations(labels, visible: true) { [weak module] lineNumber in
                    guard let line = byLine[lineNumber], !line.isUncommitted else { return }
                    module?.showCommitDiff(hash: line.commitHash, fileURL: url)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.editorVC.setBlameAnnotations([:], visible: false)
                if reportFailure, let window = self.window {
                    self.showsGitBlame = false
                    self.toolbarController.refresh()
                    NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    // MARK: - Diff tab

    private func presentDiff(_ title: String, viewer: DiffViewerViewController) {
        if diffViewer !== viewer {
            if let diffViewer { workspaceVC.removeDiff(diffViewer) }
            diffViewer = viewer
            viewer.onLayoutChange = { [weak self] in self?.refreshSplitButton() }
            workspaceVC.addDiff(viewer)
        }
        diffTitle = title
        if showingDiff { refreshBreadcrumbs() }
        setDiffVisible(true)
        updateToolbarTitle()
        rebuildTabs()
    }

    private func dismissDiff(_ viewer: DiffViewerViewController) {
        guard diffViewer === viewer else { return }
        workspaceVC.removeDiff(viewer)
        diffViewer = nil
        navigationHistory.remove(.diff)
        setDiffVisible(false)
        rebuildTabs()
    }

    private func setDiffVisible(_ visible: Bool) {
        guard showingDiff != visible else { return }
        showingDiff = visible
        if visible {
            if !findBar.isHidden { findBarDismissed() }
            editorVC.captureViewport()
            if let viewer = diffViewer { window?.makeFirstResponder(viewer.view) }
        }
        workspaceVC.setDiffVisible(visible)
        diffViewer?.view.isHidden = !visible
        refreshBreadcrumbs()
        tabBar.selectTab(id: selectedTab)
        recordTabVisit()
        if !visible { editorVC.focus() }
        updateToolbarTitle()
        refreshInspector()
    }

    private var selectedTab: TabID? {
        showingDiff ? .diff : documents.activeDocumentID.map(TabID.document)
    }

    private var displayedLocation: NavigationHistory.Location? {
        selectedTab.map { .init(tab: $0, offset: showingDiff ? 0 : editorVC.navigationOffset) }
    }

    private func recordTabVisit() {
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

    private func recordJump(from origin: NavigationHistory.Location?) {
        guard !traversingHistory, let destination = displayedLocation, destination != origin else { return }
        if let origin, origin.tab == destination.tab {
            navigationHistory.updateCurrent(origin)
            navigationHistory.record(destination)
        } else {
            navigationHistory.updateCurrent(destination)
        }
        refreshHistoryButtons()
    }

    private func refreshHistoryButtons() {
        tabBar.updateHistory(back: navigationHistory.canGoBack, forward: navigationHistory.canGoForward)
    }

    private func navigateHistory(back: Bool) {
        if let current = displayedLocation { navigationHistory.updateCurrent(current) }
        guard let location = back ? navigationHistory.goBack() : navigationHistory.goForward() else { return }
        traversingHistory = true
        tabBarDidSelectTab(id: location.tab)
        if case .document = location.tab { editorVC.restoreNavigationOffset(location.offset) }
        traversingHistory = false
        refreshHistoryButtons()
    }

    private func rebuildTabs() {
        var items = documents.documents.map(tabItem)
        if diffViewer != nil { items.insert(TabItem(id: .diff, title: diffTitle, isModified: false), at: 0) }
        tabBar.setTabs(items, selectedID: selectedTab)
    }

    // MARK: - Documents

    func newDocument() {
        setDiffVisible(false)
        documents.newDocument()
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
        do {
            let previous = documents.activeDocumentID
            let opened = try documents.openFile(url: url, inNewTab: inNewTab)
            setDiffVisible(false)
            RecentItems.addFile(url)
            if opened.id == previous { sidebarVC.revealFile(url) }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func openSearchMatch(_ url: URL, line: WorkspaceSearchLineMatch, range: NSRange) {
        searchNavigationTask?.cancel()
        let origin = displayedLocation
        do {
            let document = try documents.openFile(url: url, inNewTab: true)
            setDiffVisible(false)
            RecentItems.addFile(url)
            if editorVC.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview) {
                recordJump(from: origin)
                return
            }
            searchNavigationTask = Task { [weak self, documents] in
                await documents.refreshFileFromDisk(id: document.id)
                guard !Task.isCancelled, let self, documents.activeDocumentID == document.id, !self.showingDiff else { return }
                if self.editorVC.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview) {
                    self.recordJump(from: origin)
                    return
                }
                guard let window = self.window else { return }
                let alert = NSAlert()
                alert.messageText = "The match has changed in the editor."
                alert.informativeText = "Project Search reads files from disk. Run the search again after saving or discarding any edits."
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        } catch {
            if let window { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    func saveDocument() {
        guard !showingDiff, let document = documents.activeDocument else { return }
        if document.fileURL == nil {
            saveAs(id: document.id)
        } else {
            _ = save(id: document.id)
        }
    }

    func saveDocumentAs() {
        guard !showingDiff, let id = documents.activeDocumentID else { return }
        saveAs(id: id)
    }

    private func save(id: DocumentID) -> Bool {
        do {
            try documents.save(id: id)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    private func saveAs(id: DocumentID, afterSave: (() -> Void)? = nil) {
        guard let window, documents.document(id: id) != nil else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url,
                  self.documents.document(id: id) != nil else { return }
            do {
                try self.documents.save(id: id, to: url)
                RecentItems.addFile(url)
                afterSave?()
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    func closeCurrentTab() {
        if showingDiff {
            diffViewer?.onClose?()
            return
        }
        guard let id = documents.activeDocumentID else { return }
        requestClose(id: id)
    }

    private func requestClose(id: DocumentID) {
        guard let window, window.attachedSheet == nil, let document = documents.document(id: id) else { return }
        guard document.isModified else {
            close(id: id)
            return
        }

        let alert = NSAlert()
        alert.messageText = "Save changes to \(document.displayName)?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, let current = self.documents.document(id: id) else { return }
            switch response {
            case .alertFirstButtonReturn:
                if current.fileURL == nil {
                    self.saveAs(id: id) { [weak self] in self?.close(id: id) }
                } else if self.save(id: id) {
                    self.close(id: id)
                }
            case .alertSecondButtonReturn:
                self.close(id: id)
            default:
                break
            }
        }
    }

    private func close(id: DocumentID) {
        documents.closeDocument(id: id)
        if documents.documents.isEmpty { newDocument() }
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
        workspace.openFolder(url)
        RecentItems.addFolder(url)
    }

    private func showSidebarAndOpen(_ url: URL) {
        revealSidebar()
        sidebarVC.openFolder(url)
    }

    private func revealSidebar() {
        sidebarItem.isCollapsed = false
    }

    func toggleSidebar() {
        if isSidebarVisible {
            let wasFocused = (window?.firstResponder as? NSView)?.isDescendant(of: sidebarHost) == true
            sidebarItem.isCollapsed = true
            if wasFocused, !showingDiff { editorVC.focus() }
        } else {
            revealSidebar()
        }
    }

    func showFind() {
        setDiffVisible(false)
        workspaceVC.setFindBarVisible(true)
        findBar.activate()
    }

    func showGoToLine() {
        setDiffVisible(false)
        let a = NSAlert()
        a.messageText = "Go to Line"
        a.addButton(withTitle: "Go")
        a.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.placeholderString = "Line number"
        a.accessoryView = input
        a.beginSheetModal(for: window!) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn, let ln = Int(input.stringValue) else { return }
            let origin = self.displayedLocation
            self.editorVC.goToLine(ln)
            self.recordJump(from: origin)
        }
    }

    func showQuickOpen() {
        guard let w = window else { return }
        if let qo = quickOpen, qo.isVisible {
            qo.dismiss()
            return
        }

        languageSupport?.dismissPicker()
        if quickOpen == nil {
            quickOpen = QuickOpenPanel(relativeTo: w, source: .files(workspace, open: { [weak self] in self?.openFile($0) }))
            quickOpen?.onDismiss = { [weak self] in
                if self?.showingDiff == false { self?.editorVC.focus() }
            }
        }
        workspace.refreshFileIndex()
        quickOpen?.present(in: w)
    }

    // MARK: - Store events

    private func handle(_ event: EditorEvent) {
        switch event {
        case let .workspaceOpened(url):
            searchNavigationTask?.cancel()
            prefersGoWorkspace = true
            showSidebarAndOpen(url)
            updateToolbarTitle()
            refreshBranch()
            refreshBreadcrumbs()
            refreshInspectorFile()
            activateLanguageForContext()
            if showsGitBlame { refreshGitBlame() }
        case .documentOpened:
            rebuildTabs()
        case let .documentClosed(id):
            navigationHistory.remove(.document(id))
            refreshHistoryButtons()
            rebuildTabs()
        case .activeDocumentChanged:
            prefersGoWorkspace = false
            let document = documents.activeDocument
            tabBar.selectTab(id: selectedTab)
            refreshBreadcrumbs()
            refreshBranch(force: false)
            statusBar.updateLanguage(document?.language ?? .plainText)
            window?.title = "LiteEdit — \(document?.displayName ?? "Untitled")"
            updateToolbarTitle()
            inspectorVC.setSymbol(nil)
            refreshInspectorFile()
            recordTabVisit()
            if let url = document?.fileURL { sidebarVC.revealFile(url) }
            activateLanguageForContext()
            if showsGitBlame { refreshGitBlame() }
        case let .documentContentChanged(id, _):
            if let document = documents.document(id: id) { tabBar.updateTab(tabItem(document)) }
            if id == documents.activeDocumentID {
                workspaceVC.breadcrumbs.clearSymbols()
                refreshInspectorFile(after: .milliseconds(180))
                if showsGitBlame { refreshGitBlame(after: .milliseconds(250)) }
            }
        case let .documentSaved(id, _, _):
            guard let document = documents.document(id: id) else { return }
            tabBar.updateTab(tabItem(document))
            if id == documents.activeDocumentID {
                refreshBreadcrumbs()
                refreshBranch(force: false)
                statusBar.updateLanguage(document.language)
                window?.title = "LiteEdit — \(document.displayName)"
                updateToolbarTitle()
                refreshInspectorFile()
                activateLanguageForContext()
                if showsGitBlame { refreshGitBlame() }
            }
        case let .documentLanguageChanged(id):
            guard let document = documents.activeDocument, document.id == id else { return }
            workspaceVC.breadcrumbs.clearSymbols()
            inspectorVC.setSymbol(nil)
            statusBar.updateLanguage(document.language)
            refreshInspectorFile()
            refreshSplitButton()
            activateLanguageForContext()
        case .moduleActivated(ModuleID.languageSupport.rawValue):
            attachOutline()
            languageSupport?.refreshSymbolInspection()
        case .repositoryCheckout, .repositoryCommitted:
            drawerVC.log(event == .repositoryCheckout ? "Git · Checked out revision" : "Git · Commit created")
            refreshBranch()
            if showsGitBlame { refreshGitBlame() }
        case let .moduleSettingsChanged(change):
            handleSettingsChange(change)
        default:
            break
        }
    }

    private func tabItem(_ document: Document) -> TabItem {
        TabItem(id: .document(document.id), title: document.displayName, isModified: document.isModified,
                icon: document.fileURL.map(workspaceFileIcon) ?? .document)
    }

    // MARK: - EditorViewControllerDelegate

    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int) {
        statusBar.updateCursor(line: line, col: col)
        if !traversingHistory, let location = displayedLocation { navigationHistory.updateCurrent(location) }
        workspaceVC.breadcrumbs.updateCursor(offset: vc.selectedUTF16Range.location)
        languageSupport?.refreshSymbolInspection()
    }

    // MARK: - TabBarViewDelegate

    func tabBarDidSelectTab(id: TabID) {
        switch id {
        case let .document(id):
            documents.selectDocument(id: id)
            setDiffVisible(false)
        case .diff:
            setDiffVisible(true)
        }
    }

    func tabBarDidCloseTab(id: TabID) {
        switch id {
        case let .document(id): requestClose(id: id)
        case .diff: diffViewer?.onClose?()
        }
    }

    // MARK: - SidebarDelegate

    func sidebarDidSelectFile(_ url: URL, inNewTab: Bool) {
        openFile(url, inNewTab: inNewTab)
    }

    // MARK: - FindBarDelegate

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
        workspaceVC.setFindBarVisible(false)
        editorVC.focus()
    }
    func findBarMatchCount(_ text: String, caseSensitive: Bool, regex: Bool) -> Int {
        editorVC.matchCount(text, caseSensitive: caseSensitive, regex: regex)
    }

    // MARK: - Session persistence

    func saveSession() {
        editorVC.captureViewport()
        let files = documents.documents.compactMap(\.fileURL)
        var cursors: [String: Int] = [:]
        for document in documents.documents {
            if let path = document.fileURL?.path {
                cursors[path] = editorVC.caretOffset(for: document.id)
            }
        }
        sessions.save(SessionSnapshot(
            folder: workspace.rootURL, files: files, activeFile: documents.activeDocument?.fileURL,
            cursors: cursors, windowZoomed: window?.isZoomed ?? false))
    }

    func restoreSession() {
        let snapshot = sessions.load()
        if let folder = snapshot.folder {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
                openFolderDirect(folder)
            }
        }

        let starterID = documents.activeDocumentID
        var openedFiles: [URL] = []
        var openedIDs: [String: DocumentID] = [:]
        for url in snapshot.files where FileManager.default.fileExists(atPath: url.path) {
            guard let document = try? documents.openFile(url: url, inNewTab: true) else { continue }
            openedFiles.append(url)
            openedIDs[url.path] = document.id
            RecentItems.addFile(url)
            editorVC.setCaretOffset(snapshot.cursors[url.path] ?? 0, for: document.id)
        }
        if !openedFiles.isEmpty, let starterID { documents.closeDocument(id: starterID) }
        if let active = snapshot.restoredActiveFile(among: openedFiles), let id = openedIDs[active.path] {
            documents.selectDocument(id: id)
        }
        if snapshot.windowZoomed, let window, !window.isZoomed {
            DispatchQueue.main.async { [weak window] in window?.zoom(nil) }
        }
    }
}
