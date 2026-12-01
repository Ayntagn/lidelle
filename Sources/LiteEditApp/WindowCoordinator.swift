import AppKit
import LiteEditBuiltins
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditSyntax
import LiteEditWorkspaceUI


final class WindowCoordinator: NSWindowController, NSWindowDelegate, EditorViewControllerDelegate,
    FindBarDelegate, WorkspacePluginHost
{
    let splitController = NSSplitViewController()
    var sidebarItem: NSSplitViewItem!
    var inspectorItem: NSSplitViewItem!
    var centerItem: NSSplitViewItem!
    var workspaceVC: WorkspaceViewController!
    var inspectorVC: InspectorViewController?
    var requestedInspectorSection: InspectorViewController.Section = .information
    var pendingInspectorSymbol: InspectorViewController.Symbol?
    var drawerVC: BottomDrawerViewController?
    var pendingDrawerDiagnostics: (rows: [BottomDrawerViewController.Diagnostic], errors: Int, warnings: Int) = ([], 0, 0)
    var pendingActivity = BottomDrawerViewController.ActivityLog()
    var drawerDiagnosticMenu: BottomDrawerViewController.DiagnosticMenu? {
        didSet { drawerVC?.diagnosticMenu = drawerDiagnosticMenu }
    }
    var toolbarController: WindowToolbarController!
    var splitObservations: [NSKeyValueObservation] = []
    var hasOpenedInspector = false
    var wantsSidebar = true
    var wantsInspector = false
    var wantsDrawer = false
    var applyingPanelVisibility = false
    var prefersInspectorInNarrowWindow = false
    var sidebarHost: SidebarPanelHost!
    var tabBar: TabBarView { focusedPane.tabBar }
    var findBar: FindBarView? { workspaceVC.findBar }
    var focusedPane: EditorPaneViewController { workspaceVC.focusedPane }
    var panes: [PaneID: EditorPaneViewController] { workspaceVC.splitContainer.panes }
    var editorVC: EditorViewController { focusedPane.editor }
    var statusBar: StatusBarView!

    var quickOpen: QuickOpenPanel?
    var fileIndexIdleTask: Task<Void, Never>?
    var recentProjectsPicker: QuickOpenPanel?
    var recentTabSwitcher: RecentTabSwitcher?
    var welcomeRequested = false
    let recentDefaults: UserDefaults
    var commandPalette: QuickOpenPanel?
    lazy var floatingPickers = FloatingPickerCoordinator { [weak self] in self?.focusEditorResponder() }
    private var keyMonitor: Any?
    var workspaceReadTask: Task<Void, Never>?
    var formatTask: Task<Void, Never>?
    var settingsWindow: SettingsWindowController?
    private var themeObservation: NSObjectProtocol?
    var startupThemeErrors: [ThemeFileError] = []
    var terminating = false
    var delayingPluginDemand = false
    var startupSessionSnapshot: SessionSnapshot?
    var deferredRestore: Task<Void, Never>?
    var startupActions: [(WindowCoordinator) -> Void] = []
    var skipRestoredFilesRefreshOnNextKey = false
    var restoringLayout = false
    var pluginActivationTasks: [String: Task<Void, Never>] = [:]
    let pluginViews = WindowPluginViews()
    var pluginDecorations: [DocumentID: [PluginInstance: [PluginDecoration]]] = [:]
    var pluginStatus: [PluginInstance: [String: PluginStatus]] = [:]
    var pluginActions: [PluginInstance: [DocumentID: [WorkspaceAction]]] = [:]

    let documents: DocumentStore
    private let presentations: EditorPresentationRegistry
    let workspace: WorkspaceService
    let events: EventBus
    let commands: CommandRegistry
    let panels = PanelRegistry()
    let modules: PluginRegistry
    let settings: ModuleSettingsStore
    let externalPluginDirectory: URL
    var externalPlugins: [String: ExternalPluginLoader.Entry] = [:]
    let themeManager: ThemeManager
    let themeCatalog: ThemeCatalog
    typealias CloseConfirmation = (Document, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    let confirmClose: CloseConfirmation
    var confirmingClose = false
    var approvedWindowClose = false
    let sessions: SessionStore
    let workspaceToken = UUID()
    var sessionSaveTask: Task<Void, Never>?
    var hasRestoredSession = false
    var reconcilingPanes = false
    var displayedPaneID: PaneID?
    var displayedDocumentID: DocumentID?
    var fileDetailsTask: Task<Void, Never>?
    var branch: String?
    var requestedPanel = SidebarPanel.explorer
    var currentPanel = SidebarPanel.explorer
    var diffViewer: DiffViewerViewController?
    var diskComparisonTask: Task<Void, Never>?
    var diffTitle = ""
    var diffPane: EditorPaneViewController? { diffViewer?.parent as? EditorPaneViewController }
    var showingDiff: Bool { focusedPane.showingDiff }
    var navigationHistory: NavigationHistory {
        get { focusedPane.history }
        set { focusedPane.history = newValue }
    }
    var traversingHistory = false
    var languageServerActivity: String?
    var localHoverResolver: LocalSymbolHoverResolver?
    var restoredMediaStates: [EditorTabID: SessionMediaViewState] = [:]
    var activeEditor: EditorViewController { editorVC }
    var isClosing: Bool { terminating || approvedWindowClose || confirmingClose }
    var hasSelectedTab: Bool { selectedTab != nil }
    var showsWelcome: Bool { workspaceVC.showsWelcome }
    var editorLayout: EditorPaneTree { documents.paneTree }
    var commandEditor: EditorViewController? {
        guard !showingDiff, !showsMediaPreview, documents.activeDocumentID != nil, window?.attachedSheet == nil,
              editorVC.acceptsEditorCommands else { return nil }
        return editorVC
    }

    init(commands: CommandRegistry, defaults: UserDefaults = .standard,
         themeCatalog: ThemeCatalog = ThemeCatalog(), startsWithWelcome: Bool = false,
         confirmClose: CloseConfirmation? = nil,
         externalPluginDirectory: URL = ExternalPluginLoader.defaultDirectory,
         pluginDescriptors: @MainActor (any WorkspacePluginHost) -> [PluginDescriptor] = { Builtins.descriptors(for: $0) }) {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: startsWithWelcome
        )
        w.minSize = NSSize(width: 640, height: 420)
        w.title = "Lidelle"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.acceptsMouseMovedEvents = true
        if !w.setFrameUsingName("MainWindow") { w.center() }
        w.setFrameAutosaveName("MainWindow")
        w.backgroundColor = .windowBackgroundColor

        let events = EventBus()
        self.events = events
        delayingPluginDemand = startsWithWelcome
        let documents = DocumentStore(events: events)
        self.documents = documents
        workspace = WorkspaceService(events: events)
        self.commands = commands
        recentDefaults = defaults
        sessions = SessionStore(defaults: defaults)
        self.confirmClose = confirmClose ?? Self.showCloseConfirmation
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        self.settings = settings
        self.externalPluginDirectory = externalPluginDirectory
        self.themeCatalog = themeCatalog
        themeManager = ThemeManager(settings: settings, catalog: themeCatalog)
        presentations = EditorPresentationRegistry(documents: documents, events: events, themeManager: themeManager)
        let contributions = WindowPluginContributions()
        modules = PluginRegistry(context: ModuleContext(
            workspace: workspace, documents: documents, commands: commands,
            panels: panels, events: events), settings: settings, sinks: PluginHostSinks(update: contributions.receive))
        super.init(window: w)
        contributions.window = self
        w.delegate = self
        applyAppearance()
        buildUI(events: events)
        documents.hasUncommittedInput = { [weak self] id in
            guard let self else { return false }
            if self.reviewWindow?.hasMarkedText(for: id) == true { return true }
            guard let responder = self.window?.firstResponder as? NSTextView,
                  responder.hasMarkedText() else { return false }
            return self.workspaceVC.splitContainer.panes.values.contains {
                $0.editor.presentedDocumentID == id && responder.isDescendant(of: $0.editor.view)
            }
        }
        themeObservation = NotificationCenter.default.addObserver(
            forName: ThemeManager.didChangeNotification, object: themeManager, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySurfaceAppearance() }
        }
        applySurfaceAppearance()
        loadCustomThemes()
        installPlugins(pluginDescriptors(self))
        installEditorPreferenceCommands()
        installHoverCommand()
        installPaneCommands()
        installWorkspaceChromeCommands()
        installWorkspaceNavigationCommands()
        installRecentNavigationCommands()
        installPluginManagementCommands()
        reloadExternalPlugins(reportIssues: false)
        events.subscribe { [weak self] event in self?.handle(event) }
        if startsWithWelcome {
            let snapshot = sessions.load()
            startupSessionSnapshot = snapshot
            if !snapshot.hasRestoreCandidates { updateWelcome() }
            // The content controller can resize the window as it is installed.
            if snapshot.windowZoomed { Self.applyRestoredZoom(to: w) }
        } else {
            newDocument()
        }
        installKeyMonitor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        fileIndexIdleTask?.cancel()
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        if let themeObservation { NotificationCenter.default.removeObserver(themeObservation) }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if self.handleRecentNavigation(event, in: event.window) { return nil }
            if event.type == .flagsChanged { return event }
            if event.type == .leftMouseDown {
                if event.window === self.window, let content = self.window?.contentView,
                   let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
                   let pane = self.workspaceVC.splitContainer.panes.values.first(where: { hit.isDescendant(of: $0.view) }),
                   hit.isDescendant(of: pane.tabBar) == false {
                    if self.workspaceVC.isFindVisible, pane.id != self.editorLayout.focusedPaneID {
                        let id = pane.id
                        // Let AppKit deliver the click before the relocated HUD can cover it.
                        DispatchQueue.main.async { [weak self] in self?.focusPane(id, moveResponder: false) }
                    } else {
                        self.focusPane(pane.id, moveResponder: false)
                    }
                }
                return event
            }
            guard let eventWindow = event.window,
                  (eventWindow.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let isWorkspace = eventWindow === self.window
            let isPaletteKey = flags == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "p"
            if isPaletteKey, isWorkspace || eventWindow.parent === self.window || eventWindow === self.commandPalette
                || self.reviewWindow?.validate(.closeTab, in: eventWindow) == true {
                return self.commands.execute(.commandPalette) ? nil : event
            }
            guard isWorkspace || eventWindow.parent === self.window else { return event }
            if isWorkspace {
                if self.handleViewZoomKey(event) || self.handleLanguageShortcut(event)
                    || (self.showingDiff && self.diffViewer?.handleNavigationKey(event) == true)
                    || self.handleExplorerShortcut(event) || self.handleWorkspaceNavigationShortcut(event)
                    || self.handleFindShortcut(event) || self.drawerVC?.handleKey(event) == true { return nil }
                if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "y" {
                    return self.commands.execute(.toggleUtilityDrawer) ? nil : event
                }
            }
            guard flags == .command, event.charactersIgnoringModifiers?.lowercased() == "p" else { return event }
            return self.commands.execute(.quickOpen) ? nil : event
        }
    }
    private func buildUI(events: EventBus) {
        sidebarHost = SidebarPanelHost()
        sidebarHost.onSelect = { [weak self] panel in self?.commands.execute(panel.command) }

        let drawerHost = NSViewController()
        drawerHost.view = NSView()
        workspaceVC = WorkspaceViewController(tree: editorLayout, drawer: drawerHost, themeManager: themeManager) { [unowned self] id in
            self.makePane(id, events: events)
        }
        workspaceVC.onAppearanceChange = { [weak self] in self?.applyWindowSurfaceAppearance() }
        workspaceVC.splitContainer.onRatioChanged = { [weak self] path, ratio in
            self?.documents.updatePaneTree { $0.setRatio(ratio, forSplitAt: path) }
        }
        workspaceVC.findBarDelegate = self
        statusBar = workspaceVC.statusBar
        statusBar.onSwitchGitBranch = { [weak self] in self?.runGitCommand(.gitSwitchBranch) }
        statusBar.onToggleDrawer = { [weak self] in self?.toggleUtilityDrawer() }
        statusBar.onShowDiagnostics = { [weak self] in self?.showDiagnostics() }
        statusBar.onLanguageServerClick = { [weak self] button in self?.showLanguageServerActions(from: button) }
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

        centerItem = NSSplitViewItem(viewController: workspaceVC)
        centerItem.minimumThickness = 320
        if #available(macOS 26.0, *) { centerItem.automaticallyAdjustsSafeAreaInsets = true }
        let inspectorHost = NSViewController()
        inspectorHost.view = AppearanceBackgroundView(fillColor: .clear)
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHost)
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
                    self.recordManualPanelVisibility(item)
                    if item === self.inspectorItem { self.refreshInspector() }
                    if item === self.sidebarItem, self.isSidebarVisible { self.updateVisiblePlugins() }
                    if item === self.workspaceVC.drawerItem {
                        if self.isDrawerVisible { self.mountDrawerIfNeeded() }
                        self.statusBar.setDrawerVisible(self.isDrawerVisible)
                    }
                }
            }
        }

        splitController.view.layoutSubtreeIfNeeded()
        sidebarItem.minimumThickness = 200
        statusBar.setDrawerVisible(isDrawerVisible)
    }

    private func installPaneCommands() {
        for command in PaneCommand.allCases {
            var descriptor = command.descriptor
            descriptor.isEnabled = { [weak self] in self?.canExecutePaneCommand(command) ?? false }
            commands.register(descriptor) { [weak self] in
                guard let self else { return }
                switch command {
                case .toggleEditorSplit: self.toggleEditorSplit()
                case .splitRight: self.splitPane(.sideBySide)
                case .splitDown: self.splitPane(.stacked)
                case .toggleDiffLayout: self.diffViewer?.toggleLayout()
                case .focusNextPane: self.focusNextPane()
                case .focusPreviousPane: self.focusPreviousPane()
                case .closePane: self.closePane()
                case .mergeAllPanes: self.mergeAllPanes()
                case .moveTabToNextPane: self.transferFocusedTab(copy: false)
                case .copyTabToNextPane: self.transferFocusedTab(copy: true)
                }
            }
        }
    }

    func canExecutePaneCommand(_ command: PaneCommand, fromKeyboardShortcut: Bool = false) -> Bool {
        guard window?.attachedSheet == nil else { return false }
        if fromKeyboardShortcut, command.descriptor.shortcut != nil {
            guard let responder = window?.firstResponder as? NSView, responder.isDescendant(of: focusedPane.view),
                  (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        }
        switch command {
        case .toggleEditorSplit: return canToggleEditorSplit
        case .splitRight: return canSplit(.sideBySide)
        case .splitDown: return canSplit(.stacked)
        case .toggleDiffLayout: return showingDiff && diffViewer != nil
        case .focusNextPane, .focusPreviousPane, .closePane, .mergeAllPanes: return editorLayout.allPanes.count > 1
        case .moveTabToNextPane, .copyTabToNextPane:
            return editorLayout.allPanes.count > 1 && !showingDiff && editorLayout.focusedDocumentID != nil
        }
    }

    private func transferFocusedTab(copy: Bool) {
        let source = editorLayout.focusedPaneID
        guard let tab = selectedTab, let drag = dragPayload(for: tab, in: source),
              let next = nextPane(after: source) else { return }
        dropTab(drag, onto: next, copy: copy)
    }

    private func nextPane(after id: PaneID) -> PaneID? {
        let panes = editorLayout.allPanes
        guard panes.count > 1, let index = panes.firstIndex(where: { $0.id == id }) else { return nil }
        return panes[(index + 1) % panes.count].id
    }

    func handleMemoryPressure(critical: Bool) {
        presentations.releaseTransientMemory()
        WorkspaceIconBadge.clearCache()
        workspace.clearFileIndex()
        commands.clearSearchCache()
        if let localHoverResolver { Task { await localHoverResolver.clearCache() } }
        mediaPreview?.releaseTransientMemory()
        if critical {
            if settings.lspStartupMode == .onDemand { languageSupport?.shutdownIdleServers() }
            unloadIdlePlugins()
        }
    }

    private func makePane(_ id: PaneID, events: EventBus) -> EditorPaneViewController {
        let editor = EditorViewController(documents: documents, events: events, paneID: id,
                                          presentations: presentations, themeManager: themeManager, settings: settings,
                                          acceptPredictionActionName: L10n.text("Accept Prediction"))
        let pane = EditorPaneViewController(id: id, editor: editor, workspace: workspace)
        editor.delegate = self
        editor.onFocus = { [weak self] in
            guard let self, !self.reconcilingPanes else { return }
            self.focusPane(id, moveResponder: false)
        }
        editor.onScopeJump = { [weak self, weak editor] offset in
            guard let self, let editor else { return }
            self.focusPane(id, moveResponder: false)
            let origin = self.displayedLocation
            editor.jumpToScope(at: offset)
            self.recordJump(from: origin)
        }
        editor.onSyntaxDocumentChanged = { [weak self, weak pane] in
            if let pane { self?.updateBreadcrumbCursor(in: pane) }
        }
        configureReviewCallbacks(for: pane)
        configureLanguageCallbacks(for: pane)
        configureHover(for: pane)
        pane.breadcrumbs.onOpenFile = { [weak self] url in
            self?.focusPane(id, moveResponder: false)
            self?.openFile(url)
        }
        pane.breadcrumbs.onNavigate = { [weak self] location in
            self?.focusPane(id, moveResponder: false)
            self?.openLanguageLocation(location)
        }
        pane.tabBar.onSelect = { [weak self] tab in self?.selectTab(tab, in: id) }
        pane.tabBar.onClose = { [weak self] tab in self?.closeTab(tab, in: id) }
        pane.tabBar.dragPayload = { [weak self] tab in self?.dragPayload(for: tab, in: id) }
        pane.tabBar.menuActions = { [weak self] tab in self?.tabMenuActions(for: tab, in: id) ?? [] }
        pane.tabBar.onDrop = { [weak self] drag, index, copy, perform in
            self?.dropTab(drag, onto: id, index: index, copy: copy, perform: perform) ?? false
        }
        pane.onDrop = { [weak self] drag, edge, copy, perform in
            self?.dropTab(drag, onto: id, edge: edge, copy: copy, perform: perform) ?? false
        }
        return pane
    }

    func canSplit(_ axis: SplitAxis) -> Bool { canSplit(editorLayout.focusedPaneID, axis: axis) }

    private var canToggleEditorSplit: Bool {
        showingDiff ? diffViewer != nil : (editorLayout.allPanes.count > 1 || canSplit(.sideBySide))
    }

    private func toggleEditorSplit() {
        if showingDiff { diffViewer?.toggleLayout() }
        else if editorLayout.allPanes.count > 1 { mergeAllPanes() }
        else { splitPane(.sideBySide) }
    }

    private func canSplit(_ id: PaneID, axis: SplitAxis) -> Bool {
        editorLayout.activeDocumentID(in: id) != nil && workspaceVC.splitContainer.panes[id]?.showingDiff == false
            && workspaceVC.splitContainer.canSplit(id, axis: axis)
    }

    @discardableResult
    func splitPane(_ axis: SplitAxis) -> Bool {
        guard canSplit(axis), let document = documents.activeDocument else { return false }
        if deferPaneChangeForFind({ $0.splitPane(axis) }) { return true }
        editorVC.finishMarkedText()
        editorVC.captureViewport()
        let viewport = editorVC.viewportState(for: document.id)
        let settings = editorVC.textSettings
        var split = editorLayout
        guard let newPane = split.splitFocused(axis: axis) else { return false }
        if let original = editorLayout.focusedPane.activeTab, let copied = split.focusedPane.activeTab {
            mediaPreview?.copyState(from: original.id, to: copied.id)
        }
        documents.updatePaneTree { $0 = split }
        guard let pane = workspaceVC.splitContainer.panes[newPane] else { return false }
        pane.editor.setTextSettings(settings)
        if let viewport { pane.editor.setViewportState(viewport, for: document.id) }
        focusPane(newPane)
        return true
    }

    func focusNextPane() {
        documents.updatePaneTree { $0.focusNextPane() }
        if !workspaceVC.findHasFocus { focusEditorResponder() }
    }

    func focusPreviousPane() {
        documents.updatePaneTree { $0.focusPreviousPane() }
        if !workspaceVC.findHasFocus { focusEditorResponder() }
    }

    func focusPane(_ id: PaneID, moveResponder: Bool = true) {
        guard editorLayout.pane(id: id) != nil else { return }
        if id != editorLayout.focusedPaneID { documents.updatePaneTree { $0.focusPane(id) } }
        if moveResponder, !workspaceVC.findHasFocus { focusEditorResponder() }
    }

    func focusEditorResponder() {
        if workspaceVC.showsWelcome { workspaceVC.focusWelcome() }
        else if showingDiff, let viewer = diffViewer { window?.makeFirstResponder(viewer.view) }
        else if focusedPane.mediaPreview != nil { mediaPreview?.focus() }
        else { editorVC.focus() }
    }

    func closePane() {
        guard editorLayout.allPanes.count > 1 else { return }
        let id = editorLayout.focusedPaneID
        requestClose { $0.closePane(id) }
    }

    func mergeAllPanes() {
        let tree = editorLayout
        guard tree.allPanes.count > 1 else { return }
        if deferPaneChangeForFind({ $0.mergeAllPanes() }) { return }
        var seen = Set(tree.focusedPane.tabs.map(\.documentID))
        var adopted: [DocumentID: EditorViewportState] = [:]
        for state in tree.allPanes where state.id != tree.focusedPaneID {
            guard let pane = workspaceVC.splitContainer.panes[state.id] else { continue }
            pane.editor.finishMarkedText()
            pane.editor.captureViewport()
            for tab in state.tabs where seen.insert(tab.documentID).inserted {
                adopted[tab.documentID] = pane.editor.viewportState(for: tab.documentID)
            }
        }
        if let shellPlugin {
            let survivors = Dictionary(uniqueKeysWithValues: tree.focusedPane.tabs.map { ($0.documentID, $0.id) })
            var adopted = survivors
            for pane in tree.allPanes where pane.id != tree.focusedPaneID {
                for tab in pane.tabs {
                    if let survivor = adopted[tab.documentID] {
                        shellPlugin.transfer(from: tab.id, to: survivor)
                    } else {
                        adopted[tab.documentID] = tab.id
                    }
                }
            }
        }
        documents.updatePaneTree { $0.mergeAllPanes() }
        for (id, viewport) in adopted { editorVC.setViewportState(viewport, for: id) }
        if !workspaceVC.findHasFocus { focusEditorResponder() }
    }

    func deferPaneChangeForFind(_ change: @escaping (WindowCoordinator) -> Void) -> Bool {
        let pane = editorLayout.focusedPaneID
        let workspace = workspaceToken
        return workspaceVC.deferPaneChangeDuringFindComposition { [weak self] in
            guard let self, !self.isClosing, self.workspaceToken == workspace,
                  self.editorLayout.focusedPaneID == pane else { return }
            change(self)
        }
    }

    func dragPayload(for tab: TabID, in paneID: PaneID) -> PaneTabDrag? {
        guard case let .document(id) = tab,
              let tab = editorLayout.pane(id: paneID)?.tabs.first(where: { $0.documentID == id }) else { return nil }
        return PaneTabDrag(workspaceToken: workspaceToken, sourcePaneID: paneID, tabID: tab.id, documentID: id)
    }

    @discardableResult
    func dropTab(_ drag: PaneTabDrag, onto target: PaneID, index: Int? = nil, edge: DropEdge? = nil,
                 copy: Bool, perform: Bool = true) -> Bool {
        let tree = editorLayout
        guard drag.workspaceToken == workspaceToken,
              let source = tree.pane(id: drag.sourcePaneID),
              source.tabs.contains(where: { $0.id == drag.tabID && $0.documentID == drag.documentID }),
              let destination = tree.pane(id: target), window?.attachedSheet == nil, !confirmingClose else { return false }
        if let edge {
            guard workspaceVC.splitContainer.canSplit(target, axis: edge.axis),
                  copy || source.id != target || source.tabs.count > 1 else { return false }
        }
        guard perform else { return true }
        if deferPaneChangeForFind({ $0.dropTab(drag, onto: target, index: index, edge: edge, copy: copy) }) { return true }
        let from = workspaceVC.splitContainer.panes[source.id]?.editor
        from?.finishMarkedText()
        from?.captureViewport()
        let viewport = from?.viewportState(for: drag.documentID)
        let duplicate = destination.tabs.first { $0.documentID == drag.documentID }
        let existingDestination = duplicate != nil
        if let shellPlugin, let duplicate, edge == nil, !copy {
            shellPlugin.transfer(from: drag.tabID, to: duplicate.id)
        }
        var moved = tree
        if let edge {
            moved.dropTabOnEdge(drag.tabID, from: source.id, onto: target, edge: edge, copy: copy)
        } else {
            moved.moveTab(drag.tabID, from: source.id, to: target, at: index, copy: copy)
        }
        if copy, let newTab = moved.focusedPane.activeTab,
           newTab.id != drag.tabID, edge != nil || !existingDestination {
            mediaPreview?.copyState(from: drag.tabID, to: newTab.id)
        }
        documents.updatePaneTree { $0 = moved }
        if let viewport, edge != nil || (!existingDestination && source.id != target) {
            editorVC.setViewportState(viewport, for: drag.documentID)
        }
        setDiffVisible(false)
        if !workspaceVC.findHasFocus { focusEditorResponder() }
        return true
    }

    private func splitActions(in id: PaneID, tab: TabID) -> [TabMenuAction] {
        [(.sideBySide, L10n.text("Split Right")), (.stacked, L10n.text("Split Down"))].map { (axis: SplitAxis, title: String) in
            let enabled = workspaceVC.splitContainer.canSplit(id, axis: axis)
            return TabMenuAction(title: title, enabled: enabled) { [weak self] in
                guard let self else { return }
                self.selectTab(tab, in: id)
                self.splitPane(axis)
            }
        }
    }

    private func tabMenuActions(for tab: TabID, in id: PaneID) -> [TabMenuAction] {
        guard let pane = panes[id] else { return [] }
        var actions = tab == .diff ? [] : splitActions(in: id, tab: tab)
        if tab != .diff, editorLayout.allPanes.count > 1 {
            actions.append(TabMenuAction(title: L10n.text("Merge All Panes")) { [weak self] in
                self?.selectTab(tab, in: id)
                self?.mergeAllPanes()
            })
        }
        if tab == .diff, diffPane === pane, let diffViewer {
            let title = diffViewer.isSideBySide ? "Show Unified Diff" : "Show Side-by-Side Diff"
            actions.append(TabMenuAction(title: L10n.text(title)) { [weak diffViewer] in diffViewer?.toggleLayout() })
        } else if case let .document(document) = tab, documents.document(id: document)?.language == .markdown,
                  modules.isEnabled(id: ModuleID.mediaPreview.rawValue), settings.isEnabled(.markdownPreview) {
            let isShowing = pane.hasMarkdownPreview && editorLayout.activeDocumentID(in: id) == document
            let title = isShowing ? "Hide Markdown Preview" : "Show Markdown Preview"
            actions.append(TabMenuAction(title: L10n.text(title)) { [weak self] in
                self?.selectTab(tab, in: id)
                self?.toggleMarkdownPreview()
            })
        }
        if case let .document(document) = tab, canShowReviewWindow, documents.document(id: document)?.isAssetPlaceholder == false {
            actions.append(TabMenuAction(title: L10n.text("Pop Out to Review Window")) { [weak self] in
                self?.reviewTab(document, in: id)
            })
        }
        if let drag = dragPayload(for: tab, in: id) {
            let next = nextPane(after: id)
            for (title, copy) in [(L10n.text("Move to Next Pane"), false), (L10n.text("Copy to Next Pane"), true)] {
                actions.append(TabMenuAction(title: title, enabled: next != nil) { [weak self] in
                    if let next { self?.dropTab(drag, onto: next, copy: copy) }
                })
            }
        }
        for back in [true, false] {
            let title = back ? "Go Back" : "Go Forward"
            let enabled = back ? pane.history.canGoBack : pane.history.canGoForward
            actions.append(TabMenuAction(title: L10n.text(title), enabled: enabled) { [weak self] in
                self?.focusPane(id, moveResponder: false)
                self?.navigateHistory(back: back)
            })
        }
        if pane.tabBar.tabs.count > 1 {
            let selected = pane.showingDiff ? TabID.diff : editorLayout.activeDocumentID(in: id).map(TabID.document)
            let tabs = pane.tabBar.tabs.map { item in
                TabMenuAction(title: item.title, selected: item.id == selected) { [weak self] in
                    self?.selectTab(item.id, in: id)
                }
            }
            actions.append(TabMenuAction(title: L10n.text("Editor Tabs"), children: tabs))
        }
        actions.append(TabMenuAction(title: L10n.text("Close Tab")) { [weak self] in self?.closeTab(tab, in: id) })
        if let drag = dragPayload(for: tab, in: id), let pane = editorLayout.pane(id: id) {
            let others = pane.tabs.filter { $0.id != drag.tabID }.map(\.id)
            actions.append(TabMenuAction(title: L10n.text("Close Other Tabs"), enabled: !others.isEmpty) { [weak self] in
                self?.requestClose { tree in
                    for other in others { tree.closeTab(other, in: id) }
                }
            })
        }
        return actions
    }

    var isSidebarVisible: Bool { !sidebarItem.isCollapsed }
    var isInspectorVisible: Bool { !inspectorItem.isCollapsed }
    var isDrawerVisible: Bool { !workspaceVC.drawerItem.isCollapsed }

    func updatePaneMinimumSize() {
        let minimum = workspaceVC.splitContainer.minimumContentSize
        centerItem.minimumThickness = max(320, minimum.width)
        if let window {
            let minimumWindow = NSSize(width: max(640, minimum.width + 2),
                                       height: max(420, workspaceVC.minimumEditorHeight + contentChromeHeight(in: window)))
            window.minSize = minimumWindow
            let size = windowWillResize(window, to: window.frame.size)
            if window.frame.size != size {
                var frame = window.frame
                frame.origin.y += frame.height - size.height
                frame.size = size
                window.setFrame(frame, display: true)
            }
        }
        updatePanelVisibility()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let size = NSSize(width: max(sender.minSize.width, frameSize.width),
                          height: max(sender.minSize.height, frameSize.height))
        updatePanelVisibility(for: size, expanding: false)
        return size
    }

    func windowDidResize(_ notification: Notification) { updatePanelVisibility() }
    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int) {
        guard let workspaceVC, !reconcilingPanes else { return }
        if let pane = workspaceVC.splitContainer.panes.values.first(where: { $0.editor === vc }) {
            updateBreadcrumbCursor(in: pane)
            if !pane.showingDiff, let tab = editorLayout.activeDocumentID(in: pane.id).map(TabID.document),
               !traversingHistory {
                let location = NavigationHistory.Location(tab: tab, offset: vc.navigationOffset)
                if pane.history.current?.tab == tab { pane.history.updateCurrent(location) }
                else { pane.history.record(location) }
            }
        }
        guard vc === editorVC, !showingDiff, !showsMediaPreview else { return }
        if workspaceVC.isFindVisible { findBar?.editorSelectionChanged(to: vc.selectedUTF16Range) }
        if settings.inlineBlameEnabled { refreshInlineBlame(line: line) }
        statusBar.updateCursor(line: line, col: col)
        languageSupport?.cursorMoved()
    }

    func selectTab(_ tab: TabID, in paneID: PaneID) {
        leaveWelcome()
        switch tab {
        case let .document(id):
            guard let selected = editorLayout.pane(id: paneID)?.tabs.first(where: { $0.documentID == id }) else { return }
            documents.updatePaneTree {
                $0.selectTab(selected.id, in: paneID)
                $0.focusPane(paneID)
            }
            setDiffVisible(false)
            focusEditorResponder()
        case .diff:
            focusPane(paneID, moveResponder: false)
            setDiffVisible(true)
        }
    }

    // MARK: - SidebarDelegate
}
