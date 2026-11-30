import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditGit
import LiteEditLSP

final class WindowCoordinator: NSWindowController,
    EditorViewControllerDelegate,
    NSWindowDelegate,
    SidebarDelegate,
    FindBarDelegate
{
    private let splitController = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private var inspectorItem: NSSplitViewItem!
    private var centerItem: NSSplitViewItem!
    private var workspaceVC: WorkspaceViewController!
    private let inspectorVC = InspectorViewController()
    let drawerVC = BottomDrawerViewController()
    private var toolbarController: WindowToolbarController!
    private var splitObservations: [NSKeyValueObservation] = []
    private var hasOpenedInspector = false
    private var sidebarVC: SidebarViewController!
    private var sidebarHost: SidebarPanelHost!
    private var tabBar: TabBarView { workspaceVC.tabBar }
    private var focusedPane: EditorPaneViewController { workspaceVC.focusedPane }
    private var findBar: FindBarView!
    private var editorVC: EditorViewController { focusedPane.editor }
    private var statusBar: StatusBarView!

    private var quickOpen: QuickOpenPanel?
    private(set) var commandPalette: QuickOpenPanel?
    private var keyMonitor: Any?
    private var searchNavigationTask: Task<Void, Never>?
    private(set) var formatTask: Task<Void, Never>?
    private var languageActivationTask: Task<Void, Never>?
    private weak var languageSupport: LanguageSupportModule?
    private weak var sourceControl: SourceControlModule?
    private weak var markdownPreview: MarkdownPreviewModule?
    private var settingsWindow: SettingsWindowController?
    private var themeObservation: NSObjectProtocol?
    private var startupThemeErrors: [ThemeFileError] = []
    private let gitViewport = GitViewportChanges()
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
    let themeManager: ThemeManager
    private let themeCatalog: ThemeCatalog
    typealias CloseConfirmation = (Document, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    private let confirmClose: CloseConfirmation
    private var confirmingClose = false
    private let sessions: SessionStore
    private let workspaceToken = UUID()
    private var sessionSaveTask: Task<Void, Never>?
    private var hasRestoredSession = false
    private var reconcilingPanes = false
    private var displayedPaneID: PaneID?
    private var displayedDocumentID: DocumentID?
    var editorLayout: EditorPaneTree { documents.paneTree }
    private var fileDetailsTask: Task<Void, Never>?
    private var branchTask: Task<Void, Never>?
    private var branch: String?
    private var branchDirectory: URL?
    private var requestedPanel = SidebarPanel.explorer
    private var currentPanel = SidebarPanel.explorer
    private var diffViewer: DiffViewerViewController?
    private var diffTitle = ""
    private var diffPane: EditorPaneViewController? { diffViewer?.parent as? EditorPaneViewController }
    private var showingDiff: Bool { focusedPane.showingDiff }
    private(set) var navigationHistory: NavigationHistory {
        get { focusedPane.history }
        set { focusedPane.history = newValue }
    }
    private var traversingHistory = false
    private var languageServerActivity: String?
    var activeEditor: EditorViewController { editorVC }
    var hasSelectedTab: Bool { selectedTab != nil }
    var commandEditor: EditorViewController? {
        guard !showingDiff, documents.activeDocumentID != nil, window?.attachedSheet == nil,
              editorVC.acceptsEditorCommands else { return nil }
        return editorVC
    }

    init(commands: CommandRegistry, defaults: UserDefaults = .standard,
         themeCatalog: ThemeCatalog = ThemeCatalog(), confirmClose: CloseConfirmation? = nil) {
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
        sessions = SessionStore(defaults: defaults)
        self.confirmClose = confirmClose ?? Self.showCloseConfirmation
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        self.settings = settings
        self.themeCatalog = themeCatalog
        themeManager = ThemeManager(settings: settings, catalog: themeCatalog)
        modules = ModuleRegistry(context: ModuleContext(
            workspace: workspace, documents: documents, commands: commands,
            panels: panels, events: events), settings: settings)
        super.init(window: w)
        w.delegate = self
        applyAppearance()
        buildUI(events: events)
        themeObservation = NotificationCenter.default.addObserver(
            forName: ThemeManager.didChangeNotification, object: themeManager, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySurfaceAppearance() }
        }
        applySurfaceAppearance()
        loadCustomThemes()
        installSidebarModules()
        gitViewport.onSnapshot = { [weak self] key, markers in
            guard let self, self.documents.document(id: key.id)?.fileURL == key.url else { return }
            for pane in self.workspaceVC.splitContainer.panes.values where !pane.showingDiff {
                pane.editor.setGitLineChanges(markers, for: key.id, revision: key.revision)
            }
        }
        installPaneCommands()
        events.subscribe { [weak self] event in self?.handle(event) }
        newDocument()
        installKeyMonitor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        if let themeObservation { NotificationCenter.default.removeObserver(themeObservation) }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                if event.window === self.window, let content = self.window?.contentView,
                   let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
                   let pane = self.workspaceVC.splitContainer.panes.values.first(where: { hit.isDescendant(of: $0.view) }),
                   hit.isDescendant(of: pane.tabBar) == false {
                    if !self.findBar.isHidden, pane.id != self.editorLayout.focusedPaneID {
                        let id = pane.id
                        // Let AppKit deliver the click before the relocated HUD can cover it.
                        DispatchQueue.main.async { [weak self] in self?.focusPane(id, moveResponder: false) }
                    } else {
                        self.focusPane(pane.id, moveResponder: false)
                    }
                }
                return event
            }
            guard event.window === self.window || event.window?.parent === self.window,
                  event.charactersIgnoringModifiers?.lowercased() == "p",
                  (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch flags {
            case .command: return self.commands.execute(.quickOpen) ? nil : event
            case [.command, .shift]: return self.commands.execute(.commandPalette) ? nil : event
            default: return event
            }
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

        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        workspaceVC = WorkspaceViewController(tree: editorLayout, drawer: drawerVC, themeManager: themeManager) { [unowned self] id in
            self.makePane(id, events: events, presentations: presentations)
        }
        workspaceVC.splitContainer.onRatioChanged = { [weak self] path, ratio in
            self?.documents.updatePaneTree { $0.setRatio(ratio, forSplitAt: path) }
        }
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

        centerItem = NSSplitViewItem(viewController: workspaceVC)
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

    private func installPaneCommands() {
        for command in PaneCommand.allCases {
            var descriptor = command.descriptor
            descriptor.isEnabled = { [weak self] in self?.canExecutePaneCommand(command) ?? false }
            commands.register(descriptor) { [weak self] in
                guard let self else { return }
                switch command {
                case .splitRight: self.splitPane(.sideBySide)
                case .splitDown: self.splitPane(.stacked)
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
        case .splitRight: return canSplit(.sideBySide)
        case .splitDown: return canSplit(.stacked)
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

    private func makePane(_ id: PaneID, events: EventBus, presentations: EditorPresentationRegistry)
        -> EditorPaneViewController {
        let editor = EditorViewController(documents: documents, events: events, paneID: id,
                                          presentations: presentations, themeManager: themeManager, settings: settings)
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
        editor.onGitChangeClick = { [weak self] in self?.openGutterDiff(in: id) }
        configureDefinitionClick(for: pane)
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
        pane.tabBar.onBack = { [weak self] in
            self?.focusPane(id, moveResponder: false)
            self?.navigateHistory(back: true)
        }
        pane.tabBar.onForward = { [weak self] in
            self?.focusPane(id, moveResponder: false)
            self?.navigateHistory(back: false)
        }
        pane.tabBar.onToggleSplit = { [weak self] in self?.showSplitMenu(in: id) }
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

    private func canSplit(_ id: PaneID, axis: SplitAxis) -> Bool {
        editorLayout.activeDocumentID(in: id) != nil && workspaceVC.splitContainer.panes[id]?.showingDiff == false
            && workspaceVC.splitContainer.canSplit(id, axis: axis)
    }

    @discardableResult
    func splitPane(_ axis: SplitAxis) -> Bool {
        guard canSplit(axis), let document = documents.activeDocument else { return false }
        editorVC.finishMarkedText()
        editorVC.captureViewport()
        let viewport = editorVC.viewportState(for: document.id)
        let settings = editorVC.textSettings
        var newPane: PaneID?
        documents.updatePaneTree { newPane = $0.splitFocused(axis: axis) }
        guard let newPane, let pane = workspaceVC.splitContainer.panes[newPane] else { return false }
        pane.editor.setTextSettings(settings)
        if let viewport { pane.editor.setViewportState(viewport, for: document.id) }
        focusPane(newPane)
        return true
    }

    func focusNextPane() {
        documents.updatePaneTree { $0.focusNextPane() }
        focusEditorResponder()
    }

    func focusPreviousPane() {
        documents.updatePaneTree { $0.focusPreviousPane() }
        focusEditorResponder()
    }

    func focusPane(_ id: PaneID, moveResponder: Bool = true) {
        guard editorLayout.pane(id: id) != nil else { return }
        if id != editorLayout.focusedPaneID { documents.updatePaneTree { $0.focusPane(id) } }
        if moveResponder { focusEditorResponder() }
    }

    private func focusEditorResponder() {
        if showingDiff, let viewer = diffViewer { window?.makeFirstResponder(viewer.view) }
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
        documents.updatePaneTree { $0.mergeAllPanes() }
        for (id, viewport) in adopted { editorVC.setViewportState(viewport, for: id) }
        focusEditorResponder()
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
        let from = workspaceVC.splitContainer.panes[source.id]?.editor
        from?.finishMarkedText()
        from?.captureViewport()
        let viewport = from?.viewportState(for: drag.documentID)
        let existingDestination = destination.tabs.contains { $0.documentID == drag.documentID }
        documents.updatePaneTree {
            if let edge {
                $0.dropTabOnEdge(drag.tabID, from: source.id, onto: target, edge: edge, copy: copy)
            } else {
                $0.moveTab(drag.tabID, from: source.id, to: target, at: index, copy: copy)
            }
        }
        if let viewport, edge != nil || (!existingDestination && source.id != target) {
            editorVC.setViewportState(viewport, for: drag.documentID)
        }
        setDiffVisible(false)
        focusEditorResponder()
        return true
    }

    private func splitActions(in id: PaneID, tab: TabID?) -> [TabMenuAction] {
        [(.sideBySide, "Split Right"), (.stacked, "Split Down")].map { (axis: SplitAxis, title: String) in
            let enabled = tab == nil ? canSplit(id, axis: axis) : workspaceVC.splitContainer.canSplit(id, axis: axis)
            return TabMenuAction(title: title, enabled: enabled) { [weak self] in
                guard let self else { return }
                if let tab { self.selectTab(tab, in: id) } else { self.focusPane(id, moveResponder: false) }
                self.splitPane(axis)
            }
        }
    }

    private func tabMenuActions(for tab: TabID, in id: PaneID) -> [TabMenuAction] {
        var actions = tab == .diff ? [] : splitActions(in: id, tab: tab)
        if let drag = dragPayload(for: tab, in: id) {
            let next = nextPane(after: id)
            for (title, copy) in [("Move to Next Pane", false), ("Copy to Next Pane", true)] {
                actions.append(TabMenuAction(title: title, enabled: next != nil) { [weak self] in
                    if let next { self?.dropTab(drag, onto: next, copy: copy) }
                })
            }
        }
        actions.append(TabMenuAction(title: "Close Tab") { [weak self] in self?.closeTab(tab, in: id) })
        if let drag = dragPayload(for: tab, in: id), let pane = editorLayout.pane(id: id) {
            let others = pane.tabs.filter { $0.id != drag.tabID }.map(\.id)
            actions.append(TabMenuAction(title: "Close Other Tabs", enabled: !others.isEmpty) { [weak self] in
                self?.requestClose { tree in
                    for other in others { tree.closeTab(other, in: id) }
                }
            })
        }
        return actions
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
                refreshGutter: { [weak self] in self?.updateGitViewport(force: true) },
                updateBranch: { [weak self] directory, name in
                    guard let self, self.branchDirectory == directory else { return }
                    self.branchTask?.cancel()
                    self.setBranch(name)
                })
            self?.sourceControl = module
            return module
        }
        modules.register(id: MarkdownPreviewModule.moduleID) { [weak self] in
            let module = MarkdownPreviewModule(themeManager: self?.themeManager) { [weak self] id, view in
                self?.presentMarkdownPreview(view, in: id)
            }
            self?.markdownPreview = module
            return module
        }
        let settings = self.settings
        modules.register(id: ModuleID.languageSupport.rawValue) { [weak self, weak window] in
            let module = LanguageSupportModule(
                editor: { [weak self] in self?.activeEditor }, window: window, settings: settings,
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
                                                                    offset: self.editorVC.selectedUTF16Range.location)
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
                    if let picker = self?.commandPalette, picker.isVisible { picker.dismiss() }
                })
            self?.languageSupport = module
            return module
        }
        for panel in SidebarPanel.allCases {
            let descriptor = CommandDescriptor(
                id: panel.command, title: panel.title, shortcut: panel.shortcut, category: "View",
                keywords: ["sidebar", "navigator"],
                shortcutDisplay: shortcutDisplay(panel.shortcut, modifiers: [.command, .shift]),
                isEnabled: { [weak self] in
                    guard let self else { return false }
                    return panel.module.map(self.settings.isEnabled) ?? true
                }
            )
            commands.register(descriptor) { [weak self] in
                self?.showSidebarPanel(panel)
            }
        }
        for var descriptor in SourceControlModule.actions {
            let id = descriptor.id
            descriptor.isEnabled = { [weak self] in self?.settings.isEnabled(.sourceControl) == true }
            commands.register(descriptor) { [weak self] in self?.runGitCommand(id) }
        }
        for aid in ViewportAid.allCases {
            let id = CommandID("editor.toggle.\(aid.rawValue)")
            commands.register(.init(id: id, title: "Toggle \(aid.title)", category: "Editor")) { [weak self] in
                guard let settings = self?.settings else { return }
                settings.setViewportAid(aid, enabled: !settings.isViewportAidEnabled(aid))
            }
        }
        for action in LanguageSupportModule.allActions {
            var descriptor = action.descriptor
            let id = descriptor.id
            descriptor.isEnabled = { [weak self] in
                guard let self, !self.terminating else { return false }
                if id == .formatDocument { return self.canFormatDocument }
                guard self.settings.isEnabled(.languageSupport) else { return false }
                return !id.requiresGoSource || self.canUseGoSourceEditor
            }
            commands.register(descriptor) { [weak self] in self?.runLanguageCommand(id) }
        }
    }

    private func updateGitViewport(force: Bool = false) {
        let eligible = settings.gitGutterBarsEnabled && settings.isEnabled(.sourceControl) && !terminating
        if !eligible {
            for pane in workspaceVC.splitContainer.panes.values { pane.editor.clearGitLineChanges() }
            gitViewport.update([])
            return
        }
        let visible = workspaceVC.splitContainer.panes.values.compactMap { pane -> Document? in
            guard !pane.showingDiff, let id = editorLayout.activeDocumentID(in: pane.id) else { return nil }
            return documents.document(id: id)
        }
        gitViewport.update(visible, force: force)
    }

    private func openGutterDiff(in paneID: PaneID) {
        guard let id = editorLayout.activeDocumentID(in: paneID),
              let url = documents.document(id: id)?.fileURL else { return }
        Task { [weak self] in
            guard let self, !self.terminating else { return }
            do { try await self.modules.activate(id: ModuleID.sourceControl.rawValue) }
            catch { return }
            guard !self.terminating, self.editorLayout.activeDocumentID(in: paneID) == id,
                  self.documents.document(id: id)?.fileURL == url else { return }
            self.focusPane(paneID, moveResponder: false)
            self.sourceControl?.showWorktreeDiff(for: url)
        }
    }

    func runGitCommand(_ command: CommandID) {
        showSidebarPanel(.sourceControl, command: command)
    }

    private var canFormatDocument: Bool {
        guard !showingDiff, window?.attachedSheet == nil, let document = documents.activeDocument else { return false }
        return !ExternalFormatterService.tools(for: document.language).isEmpty
    }

    @discardableResult
    func formatCurrentDocument() -> Task<Void, Never>? {
        guard !terminating, canFormatDocument else { return nil }
        let editor = activeEditor
        editor.finishMarkedText()
        guard let document = documents.activeDocument else { return nil }
        let provider = languageSupport?.goFormattingProvider(for: document)
        let overrides = settings.formatterOverrides
        let root = workspace.rootURL
        formatTask?.cancel()
        let task = Task { [weak self, weak editor] in
            do {
                let edits = try await DocumentFormatter().edits(for: document, workspace: root,
                                                              overrides: overrides, goProvider: provider)
                try Task.checkCancellation()
                guard let self, !self.terminating, let editor, editor.presentedDocumentID == document.id,
                      self.documents.activeDocumentID == document.id,
                      let current = self.documents.document(id: document.id),
                      current.revision == document.revision, current.language == document.language,
                      current.fileURL == document.fileURL, !edits.isEmpty else { return }
                guard editor.applyTextEdits(edits, to: document.id, revision: document.revision,
                                            actionName: "Format Document") else {
                    self.drawerVC.log("Format · \(document.displayName) · The editor could not apply the edits.")
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.drawerVC.log("Format · \(document.displayName) · \(error.localizedDescription)")
            }
        }
        formatTask = task
        return task
    }

    func runLanguageCommand(_ command: CommandID, offset: Int? = nil) {
        if command == .formatDocument { formatCurrentDocument(); return }
        guard !terminating, settings.isEnabled(.languageSupport) else { return }
        let id = ModuleID.languageSupport.rawValue
        if modules.isActive(id: id) {
            performLanguageCommand(command, offset: offset)
            return
        }
        let source = documents.activeDocument
        let sourcePaneID = editorLayout.focusedPaneID
        Task { [weak self] in
            guard let self, !self.terminating else { return }
            do {
                try await self.modules.activate(id: id)
                guard !self.terminating, self.settings.isEnabled(.languageSupport) else { return }
                if offset != nil {
                    guard self.editorLayout.focusedPaneID == sourcePaneID,
                          self.documents.activeDocumentID == source?.id,
                          self.documents.activeDocument?.revision == source?.revision else { return }
                }
                self.performLanguageCommand(command, offset: offset)
            } catch is CancellationError {
                return
            } catch ModuleRegistry.ActivationError.disabled {
                return
            } catch {
                if let window = self.window { NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil) }
            }
        }
    }

    private func performLanguageCommand(_ command: CommandID, offset: Int?) {
        if command.requiresGoSource, prefersGoWorkspace, canUseGoSourceEditor {
            prefersGoWorkspace = false
            languageSupport?.scheduleContextUpdate()
        }
        languageSupport?.run(command, offset: offset)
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
        let goDocument = documents.activeDocument.flatMap { LanguageServerManager.supports($0) ? $0 : nil }
            ?? documents.documents.first(where: LanguageServerManager.supports)
        let file = goDocument?.fileURL
        let root = workspace.rootURL
        let preferWorkspace = prefersGoWorkspace
        guard root != nil || file != nil else { return }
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
            let uri = LSPFileURI.encode(url)
            let existing = documents.documents.first { $0.fileURL.map(LSPFileURI.encode) == uri }
            let document = try documents.openFile(url: existing?.fileURL ?? url, inNewTab: true)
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
        formatTask?.cancel()
        updateGitViewport()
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
                if let command { self.sourceControl?.runWhenReady(command) }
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
        let controller = settingsWindow ?? SettingsWindowController(settings: settings, themeManager: themeManager,
                                                                    themeCatalog: themeCatalog, workspaceWindow: window)
        settingsWindow = controller
        controller.showStartupThemeErrors(startupThemeErrors)
        startupThemeErrors.removeAll()
        controller.showWindow(nil)
    }

    private func loadCustomThemes() {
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

    private func updateSidebarAvailability() {
        for panel in SidebarPanel.allCases {
            sidebarHost.setEnabled(panel.module.map(settings.isEnabled) ?? true, for: panel)
        }
    }

    private func handleSettingsChange(_ change: ModuleSettingsStore.Change) {
        if change == .appearanceMode { applyAppearance() }
        if change == .viewportAid(.gitGutterBars) { updateGitViewport() }
        if case .enabled(.sourceControl, _) = change { updateGitViewport() }
        if change == .viewportAid(.overviewBar), !findBar.isHidden {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.findBar.isHidden else { return }
                self.findBar.refreshCount()
            }
        }
        settingsWindow?.refresh()
        commandPalette?.refreshCommands()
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

    private func applySurfaceAppearance() {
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
        languageSupport?.updatePickerSurface()
        settingsWindow?.refresh()
    }

    private func updateToolbarTitle() {
        let title = workspace.rootURL?.lastPathComponent
            ?? (showingDiff ? diffTitle : documents.activeDocument?.displayName)
            ?? "LiteEdit"
        toolbarController.updateTitle(title, branch: branch)
        toolbarController.refresh()
        refreshSplitButton()
    }

    func windowDidBecomeKey(_ notification: Notification) {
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
        for pane in workspaceVC.splitContainer.panes.values { refreshBreadcrumbs(in: pane) }
    }

    private func refreshBreadcrumbs(in pane: EditorPaneViewController) {
        if pane.showingDiff {
            pane.breadcrumbs.showDiff(diffTitle)
        } else {
            let document = editorLayout.activeDocumentID(in: pane.id).flatMap(documents.document(id:))
            pane.breadcrumbs.showDocument(document)
            if let document, let symbols = languageSupport?.documentSymbols(for: document) {
                pane.breadcrumbs.updateSymbols(symbols, for: document, offset: pane.editor.selectedUTF16Range.location)
            }
        }
    }

    private func updateDefinitionClick() {
        for pane in workspaceVC.splitContainer.panes.values { configureDefinitionClick(for: pane) }
    }

    private func configureDefinitionClick(for pane: EditorPaneViewController) {
        let id = pane.id
        pane.editor.onDefinitionClick = settings.isEnabled(.languageSupport) ? { [weak self] offset in
            self?.focusPane(id)
            self?.runLanguageCommand(.goToDefinition, offset: offset)
        } : nil
    }

    var canToggleMarkdownPreview: Bool {
        settings.isEnabled(.markdownPreview) && !showingDiff &&
            documents.activeDocument.map(MarkdownPreviewModule.supports) == true
    }

    var showsMarkdownPreview: Bool { !showingDiff && focusedPane.hasMarkdownPreview }

    private func refreshSplitButton() {
        for pane in workspaceVC.splitContainer.panes.values {
            pane.tabBar.updateSplit(label: "Editor Split and Preview", active: pane.showingDiff
                ? diffViewer?.isSideBySide == true : pane.hasMarkdownPreview)
        }
    }

    private func showSplitMenu(in id: PaneID) {
        focusPane(id, moveResponder: false)
        var actions = splitActions(in: id, tab: nil)
        if showingDiff, let diffViewer {
            actions.append(TabMenuAction(title: diffViewer.isSideBySide ? "Show Unified Diff" : "Show Side-by-Side Diff") {
                [weak diffViewer] in diffViewer?.toggleLayout()
            })
        } else if canToggleMarkdownPreview {
            actions.append(TabMenuAction(title: showsMarkdownPreview ? "Hide Markdown Preview" : "Show Markdown Preview") {
                [weak self] in self?.toggleMarkdownPreview()
            })
        }
        tabBar.showSplitMenu(actions)
    }

    func toggleMarkdownPreview() {
        guard canToggleMarkdownPreview else { return }
        let paneID = editorLayout.focusedPaneID
        let documentID = documents.activeDocumentID
        Task { [weak self] in
            guard let self else { return }
            try? await self.modules.activate(id: MarkdownPreviewModule.moduleID)
            guard self.canToggleMarkdownPreview, self.documents.activeDocumentID == documentID,
                  self.editorLayout.focusedPaneID == paneID else { return }
            self.markdownPreview?.togglePreview(in: paneID)
        }
    }

    private func presentMarkdownPreview(_ preview: MarkdownPreviewViewController?, in id: PaneID) {
        guard let pane = workspaceVC.splitContainer.panes[id] else { return }
        let previewHadFocus = pane.previewContains(window?.firstResponder as? NSView)
        pane.setMarkdownPreview(preview)
        refreshSplitButton()
        if previewHadFocus, !pane.showingDiff { pane.editor.focus() }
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
        guard showsGitBlame, !showingDiff, settings.isEnabled(.sourceControl),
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
        if diffViewer !== viewer || diffPane !== focusedPane {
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

    private func dismissDiff(_ viewer: DiffViewerViewController) {
        guard diffViewer === viewer else { return }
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

    private func setDiffVisible(_ visible: Bool) {
        guard showingDiff != visible, !visible || diffPane === focusedPane else { return }
        if visible {
            if !findBar.isHidden { findBarDismissed() }
            editorVC.captureViewport()
        }
        focusedPane.setDiffVisible(visible)
        diffViewer?.view.isHidden = !(diffPane?.showingDiff ?? false)
        refreshBreadcrumbs(in: focusedPane)
        tabBar.selectTab(id: selectedTab)
        recordTabVisit()
        if visible, let viewer = diffViewer {
            window?.makeFirstResponder(viewer.view)
            statusBar.updateCursor(line: 1, col: 1)
            statusBar.updateLanguage(.plainText)
        } else {
            editorVC.focus()
            editorVC.refreshCursor()
            statusBar.updateLanguage(documents.activeDocument?.language ?? .plainText)
        }
        if showsGitBlame { refreshGitBlame() }
        updateToolbarTitle()
        refreshInspector()
        updateGitViewport()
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
        selectTab(location.tab, in: editorLayout.focusedPaneID)
        if case .document = location.tab { editorVC.restoreNavigationOffset(location.offset) }
        traversingHistory = false
        refreshHistoryButtons()
    }

    private func rebuildTabs() {
        for state in editorLayout.allPanes {
            guard let pane = workspaceVC.splitContainer.panes[state.id] else { continue }
            var items = state.tabs.compactMap { documents.document(id: $0.documentID).map(tabItem) }
            if diffPane === pane { items.insert(TabItem(id: .diff, title: diffTitle, isModified: false), at: 0) }
            let ids = Set(items.map(\.id))
            for previous in pane.tabBar.tabs where !ids.contains(previous.id) { pane.history.remove(previous.id) }
            let selected = pane.showingDiff ? TabID.diff : editorLayout.activeDocumentID(in: state.id).map(TabID.document)
            pane.tabBar.setTabs(items, selectedID: selected)
        }
    }

    // MARK: - Documents

    func newDocument() {
        setDiffVisible(false)
        documents.newDocument()
        editorVC.focus()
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
            let paneID = editorLayout.focusedPaneID
            searchNavigationTask = Task { [weak self, documents] in
                await documents.refreshFileFromDisk(id: document.id)
                guard !Task.isCancelled, let self, self.editorLayout.focusedPaneID == paneID,
                      documents.activeDocumentID == document.id, !self.showingDiff else { return }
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
        guard !showingDiff else { return }
        editorVC.finishMarkedText()
        guard let document = documents.activeDocument else { return }
        if document.fileURL == nil {
            saveAs(id: document.id)
        } else {
            _ = save(id: document.id)
        }
    }

    func saveDocumentAs() {
        guard !showingDiff else { return }
        editorVC.finishMarkedText()
        guard let id = documents.activeDocumentID else { return }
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
        guard let selectedTab else { return }
        closeTab(selectedTab, in: editorLayout.focusedPaneID)
    }

    private func closeTab(_ tab: TabID, in id: PaneID) {
        switch tab {
        case let .document(documentID):
            guard let tab = editorLayout.pane(id: id)?.tabs.first(where: { $0.documentID == documentID }) else { return }
            requestClose { $0.closeTab(tab.id, in: id) }
        case .diff:
            if diffPane?.id == id { diffViewer?.onClose?() }
        }
    }

    private func requestClose(approved: [DocumentID: Int] = [:], _ change: @escaping (inout EditorPaneTree) -> Void) {
        guard let window, window.attachedSheet == nil, !confirmingClose else { return }
        for pane in workspaceVC.splitContainer.panes.values { pane.editor.finishMarkedText() }
        var candidate = editorLayout
        change(&candidate)
        guard candidate != editorLayout else { return }
        let remaining = candidate.referencedDocumentIDs
        guard let dirty = documents.documents.first(where: {
            $0.isModified && !remaining.contains($0.id) && approved[$0.id] != $0.revision
        }) else {
            documents.updatePaneTree(change)
            if documents.documents.isEmpty { newDocument() }
            focusEditorResponder()
            return
        }

        confirmingClose = true
        confirmClose(dirty, window) { [weak self] response in
            guard let self else { return }
            self.confirmingClose = false
            guard let current = self.documents.document(id: dirty.id) else { return }
            let proceed = { [weak self] in self?.requestClose(approved: approved, change) }
            switch response {
            case .alertFirstButtonReturn:
                if current.fileURL == nil { self.saveAs(id: current.id) { proceed() } }
                else if self.save(id: current.id) { proceed() }
            case .alertSecondButtonReturn:
                var approved = approved
                approved[dirty.id] = dirty.revision
                self.requestClose(approved: approved, change)
            default:
                break
            }
        }
    }

    private static func showCloseConfirmation(_ document: Document, _ window: NSWindow,
                                              _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Save changes to \(document.displayName)?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window, completionHandler: completion)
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
        guard let w = window, w.attachedSheet == nil else { return }
        if let qo = quickOpen, qo.isVisible {
            qo.dismiss()
            return
        }

        languageSupport?.dismissPicker()
        commandPalette?.dismiss()
        if quickOpen == nil {
            quickOpen = QuickOpenPanel(relativeTo: w, source: .files(workspace, open: { [weak self] in self?.openFile($0) }))
            quickOpen?.onDismiss = { [weak self] in
                if self?.showingDiff == false { self?.editorVC.focus() }
            }
        }
        workspace.refreshFileIndex()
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
        let palette = commandPalette ?? QuickOpenPanel(relativeTo: w, source: .commands(commands))
        commandPalette = palette
        palette.surfaceMode = settings.glassSurfaceMode
        palette.present(in: w)
    }

    // MARK: - Store events

    private func handle(_ event: EditorEvent) {
        switch event {
        case let .workspaceOpened(url):
            updateGitViewport(force: true)
            searchNavigationTask?.cancel()
            prefersGoWorkspace = true
            showSidebarAndOpen(url)
            updateToolbarTitle()
            refreshBranch()
            refreshBreadcrumbs()
            refreshInspectorFile()
            activateLanguageForContext()
            if showsGitBlame { refreshGitBlame() }
            scheduleSessionSave()
        case .paneLayoutChanged:
            let tree = editorLayout
            let retiredDiff = diffPane.flatMap { tree.pane(id: $0.id) == nil ? diffViewer : nil }
            reconcilingPanes = true
            workspaceVC.reconcile(tree)
            reconcilingPanes = false
            updateGitViewport()
            updatePaneMinimumSize()
            retiredDiff?.onClose?()
            rebuildTabs()
            refreshBreadcrumbs()
            refreshSplitButton()
            commandPalette?.refreshCommands()
            activateLanguageForContext()
            scheduleSessionSave()
        case .paneFocusChanged:
            workspaceVC.updateFocus(editorLayout.focusedPaneID)
            refreshFocusedContext()
            commandPalette?.refreshCommands()
            scheduleSessionSave()
        case .activeDocumentChanged:
            refreshFocusedContext()
        case let .documentContentChanged(id, _):
            updateGitViewport()
            if let document = documents.document(id: id) { updateTabs(for: document) }
            for pane in workspaceVC.splitContainer.panes.values where editorLayout.activeDocumentID(in: pane.id) == id {
                pane.breadcrumbs.clearSymbols()
            }
            if id == documents.activeDocumentID {
                refreshInspectorFile(after: .milliseconds(180))
                if showsGitBlame { refreshGitBlame(after: .milliseconds(250)) }
            }
        case let .documentSaved(id, _, _):
            for pane in workspaceVC.splitContainer.panes.values where pane.editor.presentedDocumentID == id {
                pane.editor.clearGitLineChanges()
            }
            updateGitViewport(force: true)
            guard let document = documents.document(id: id) else { return }
            updateTabs(for: document)
            refreshBreadcrumbs()
            scheduleSessionSave()
            if id == documents.activeDocumentID {
                refreshBranch(force: false)
                statusBar.updateLanguage(document.language)
                window?.title = "LiteEdit — \(document.displayName)"
                updateToolbarTitle()
                refreshInspectorFile()
                activateLanguageForContext()
                if showsGitBlame { refreshGitBlame() }
            }
        case let .documentLanguageChanged(id):
            for pane in workspaceVC.splitContainer.panes.values where editorLayout.activeDocumentID(in: pane.id) == id {
                pane.breadcrumbs.clearSymbols()
            }
            if let document = documents.activeDocument, document.id == id {
                inspectorVC.setSymbol(nil)
                statusBar.updateLanguage(document.language)
                refreshInspectorFile()
                refreshSplitButton()
                activateLanguageForContext()
            }
        case .moduleActivated(ModuleID.languageSupport.rawValue):
            attachOutline()
            languageSupport?.refreshSymbolInspection()
        case .repositoryCheckout, .repositoryCommitted:
            updateGitViewport(force: true)
            drawerVC.log(event == .repositoryCheckout ? "Git · Checked out revision" : "Git · Commit created")
            refreshBranch()
            if showsGitBlame { refreshGitBlame() }
        case let .moduleSettingsChanged(change):
            handleSettingsChange(change)
        default:
            break
        }
    }

    private func updatePaneMinimumSize() {
        let minimum = workspaceVC.splitContainer.minimumContentSize
        if let window {
            let minimumWindow = NSSize(width: max(640, minimum.width + 2),
                                       height: max(420, minimum.height + 112))
            window.minSize = minimumWindow
            let size = windowWillResize(window, to: window.frame.size)
            if window.frame.size != size {
                var frame = window.frame
                frame.origin.y += frame.height - size.height
                frame.size = size
                window.setFrame(frame, display: true)
            }
        }
        centerItem.minimumThickness = max(320, minimum.width)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let workspaceVC, sidebarItem != nil, inspectorItem != nil,
              editorLayout.allPanes.count > 1 else { return frameSize }
        let minimum = workspaceVC.splitContainer.minimumContentSize
        let editorWidth = max(320, minimum.width)
        let sidebarWidth = max(sidebarItem.minimumThickness, sidebarHost.frame.width) + 1
        let inspectorWidth = max(inspectorItem.minimumThickness, inspectorVC.view.frame.width) + 1
        let rightWidth = isInspectorVisible ? inspectorWidth : 0
        let leftWidth = isSidebarVisible ? sidebarWidth : 0
        if isInspectorVisible && frameSize.width < editorWidth + leftWidth + rightWidth {
            inspectorItem.isCollapsed = true
        }
        if isSidebarVisible && frameSize.width < editorWidth + leftWidth + (isInspectorVisible ? rightWidth : 0) {
            sidebarItem.isCollapsed = true
        }
        if isDrawerVisible && frameSize.height < minimum.height + 112 + workspaceVC.drawerItem.minimumThickness {
            workspaceVC.setDrawerVisible(false)
        }
        return NSSize(width: max(sender.minSize.width, frameSize.width),
                      height: max(sender.minSize.height, frameSize.height))
    }

    private func refreshFocusedContext() {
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
        prefersGoWorkspace = false
        tabBar.selectTab(id: selectedTab)
        refreshBreadcrumbs(in: focusedPane)
        refreshBranch(force: false)
        statusBar.updateLanguage(showingDiff ? .plainText : document?.language ?? .plainText)
        window?.title = "LiteEdit — \(showingDiff ? diffTitle : document?.displayName ?? "Untitled")"
        updateToolbarTitle()
        inspectorVC.setSymbol(nil)
        refreshInspectorFile()
        recordTabVisit()
        if let url = document?.fileURL { sidebarVC.revealFile(url) }
        activateLanguageForContext()
        if showsGitBlame { refreshGitBlame() }
        if showingDiff {
            statusBar.updateCursor(line: 1, col: 1)
            workspaceVC.setFindBarVisible(false)
        } else {
            editorVC.refreshCursor()
            if !findBar.isHidden { findBar.refreshCount() }
        }
    }

    private func updateTabs(for document: Document) {
        let item = tabItem(document)
        for pane in workspaceVC.splitContainer.panes.values { pane.tabBar.updateTab(item) }
    }

    private func tabItem(_ document: Document) -> TabItem {
        TabItem(id: .document(document.id), title: document.displayName, isModified: document.isModified,
                icon: document.fileURL.map(workspaceFileIcon) ?? .document)
    }

    // MARK: - EditorViewControllerDelegate

    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int) {
        guard let workspaceVC, !reconcilingPanes else { return }
        if let pane = workspaceVC.splitContainer.panes.values.first(where: { $0.editor === vc }) {
            pane.breadcrumbs.updateCursor(offset: vc.selectedUTF16Range.location)
            if !pane.showingDiff, let tab = editorLayout.activeDocumentID(in: pane.id).map(TabID.document),
               !traversingHistory {
                let location = NavigationHistory.Location(tab: tab, offset: vc.navigationOffset)
                if pane.history.current?.tab == tab { pane.history.updateCurrent(location) }
                else { pane.history.record(location) }
                pane.tabBar.updateHistory(back: pane.history.canGoBack, forward: pane.history.canGoForward)
            }
        }
        guard vc === editorVC, !showingDiff else { return }
        statusBar.updateCursor(line: line, col: col)
        languageSupport?.refreshSymbolInspection()
    }

    private func selectTab(_ tab: TabID, in paneID: PaneID) {
        focusPane(paneID, moveResponder: false)
        switch tab {
        case let .document(id):
            documents.selectDocument(id: id, in: paneID)
            setDiffVisible(false)
            editorVC.focus()
        case .diff:
            setDiffVisible(true)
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

    private func scheduleSessionSave() {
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
            layout: documents.makeSessionLayout(caretOffsets: carets, viewStates: views)))
    }

    func restoreSession() {
        let snapshot = sessions.load()
        if let folder = snapshot.folder {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
                openFolderDirect(folder)
            }
        }
        var views: [PaneID: [DocumentID: SessionEditorViewState]] = [:]
        let carets = documents.restoreSessionLayout(snapshot, viewStates: { views = $0 })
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
        if snapshot.windowZoomed, let window, !window.isZoomed {
            DispatchQueue.main.async { [weak window] in window?.zoom(nil) }
        }
    }
}
