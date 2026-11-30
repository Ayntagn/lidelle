import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditGit
import LiteEditLSP

final class WindowCoordinator: NSWindowController,
    NSSplitViewDelegate,
    EditorViewControllerDelegate,
    TabBarViewDelegate,
    SidebarDelegate,
    FindBarDelegate
{
    private var splitView: NSSplitView!
    private var sidebarVC: SidebarViewController!
    private var sidebarHost: SidebarPanelHost!
    private var editorHost: NSView!
    private var sourceSplit: NSSplitView!
    private var markdownPreviewView: NSView?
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
    private var sidebarManuallyCollapsed = false
    private var sidebarWidth: CGFloat = 220
    private var requestedPanel = SidebarPanel.explorer
    private var currentPanel = SidebarPanel.explorer
    private var diffViewer: DiffViewerViewController?
    private var diffTitle = ""
    private var showingDiff = false

    init(commands: CommandRegistry) {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        w.minSize = NSSize(width: 640, height: 420)
        w.title = "LiteEdit"
        w.isReleasedWhenClosed = false
        if !w.setFrameUsingName("MainWindow") { w.center() }
        w.setFrameAutosaveName("MainWindow")
        w.backgroundColor = Theme.background

        let events = EventBus()
        documents = DocumentStore(events: events)
        workspace = WorkspaceService(events: events)
        self.commands = commands
        let settings = ModuleSettingsStore(events: events)
        self.settings = settings
        modules = ModuleRegistry(context: ModuleContext(
            workspace: workspace, documents: documents, commands: commands,
            panels: panels, events: events), settings: settings)
        super.init(window: w)
        buildUI(events: events)
        installSidebarModules()
        events.subscribe { [weak self] event in self?.handle(event) }
        newDocument()
        installKeyMonitor()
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
    // Tab bar and status bar are OUTSIDE the NSSplitView (direct children of contentView).
    // This avoids NSSplitView layer compositing issues that made the tab bar invisible.

    private func buildUI(events: EventBus) {
        guard let cv = window?.contentView else { return }

        let tabH: CGFloat = 32
        let statusH: CGFloat = 24

        tabBar = TabBarView()
        tabBar.delegate = self
        tabBar.autoresizingMask = [.minYMargin]
        tabBar.frame = NSRect(x: 0, y: cv.bounds.height - tabH, width: cv.bounds.width, height: tabH)
        cv.addSubview(tabBar)

        statusBar = StatusBarView()
        statusBar.autoresizingMask = [.width, .maxYMargin]
        statusBar.frame = NSRect(x: 0, y: 0, width: cv.bounds.width, height: statusH)
        statusBar.onShowDiagnostics = { [weak self] in self?.runLanguageCommand(.showDiagnostics) }
        cv.addSubview(statusBar)

        findBar = FindBarView()
        findBar.delegate = self
        findBar.isHidden = true
        findBar.autoresizingMask = [.width, .minYMargin]
        findBar.frame = NSRect(x: 0, y: cv.bounds.height - tabH, width: cv.bounds.width, height: 0)
        cv.addSubview(findBar)

        splitView = NSSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.autoresizingMask = [.width, .height]
        splitView.frame = NSRect(x: 0, y: statusH, width: cv.bounds.width, height: cv.bounds.height - tabH - statusH)
        cv.addSubview(splitView)

        sidebarVC = SidebarViewController(workspace: workspace)
        sidebarVC.sidebarDelegate = self
        sidebarHost = SidebarPanelHost(frame: NSRect(x: 0, y: 0, width: sidebarWidth, height: splitView.bounds.height))
        sidebarHost.onSelect = { [weak self] panel in
            if panel == .outline { self?.runLanguageCommand(panel.command) }
            else { self?.commands.execute(panel.command) }
        }
        sidebarHost.show(.explorer, view: sidebarVC.view)
        updateSidebarAvailability()

        editorVC = EditorViewController(documents: documents, events: events)
        editorVC.delegate = self
        updateDefinitionClick()
        editorHost = NSView(frame: NSRect(x: 0, y: 0, width: splitView.bounds.width - sidebarWidth - 1,
                                         height: splitView.bounds.height))
        sourceSplit = NSSplitView(frame: editorHost.bounds)
        sourceSplit.isVertical = true
        sourceSplit.dividerStyle = .thin
        sourceSplit.autoresizingMask = [.width, .height]
        editorHost.addSubview(sourceSplit)
        let editorView = editorVC.view
        editorView.frame = sourceSplit.bounds
        editorView.autoresizingMask = [.width, .height]
        sourceSplit.addArrangedSubview(editorView)
        sourceSplit.setHoldingPriority(.defaultLow, forSubviewAt: 0)

        splitView.addSubview(sidebarHost)
        splitView.addSubview(editorHost)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        updateTabBarFrame()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.splitView.setPosition(self.sidebarWidth, ofDividerAt: 0)
        }
    }

    private func updateTabBarFrame() {
        guard let cv = window?.contentView else { return }
        let tabH: CGFloat = 32
        let editorX: CGFloat
        if sidebarHost.isHidden || splitView.isSubviewCollapsed(sidebarHost) {
            editorX = 0
        } else {
            editorX = sidebarHost.frame.width + splitView.dividerThickness
        }
        tabBar.frame = NSRect(
            x: editorX,
            y: cv.bounds.height - tabH,
            width: cv.bounds.width - editorX,
            height: tabH
        )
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
                toggleBlame: { [weak self] in self?.toggleGitBlame() })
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
                    return self.currentPanel == .outline && !self.sidebarHost.isHidden
                },
                updateStatus: { [weak self] in self?.statusBar.updateLanguageServer($0, errors: $1, warnings: $2) },
                dismissFilePicker: { [weak self] in
                    if let picker = self?.quickOpen, picker.isVisible { picker.dismiss() }
                })
            self?.languageSupport = module
            return module
        }
        for panel in SidebarPanel.allCases where panel != .outline {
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
        requestedPanel = .outline
        revealSidebar()
        showRegisteredPanel(.outline)
    }

    private func openLanguageLocation(_ location: LSPLocation) {
        guard let url = LSPFileURI.decode(location.uri) else { return }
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
                editorVC.selectUTF16Range(range)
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
        guard case let .enabled(module, enabled) = change else { return }
        updateSidebarAvailability()
        if module == .languageSupport { updateDefinitionClick() }
        if !enabled {
            if requestedPanel.module == module { requestedPanel = .explorer }
            if currentPanel.module == module { showRegisteredPanel(.explorer) }
            if module == .sourceControl {
                showsGitBlame = false
                refreshGitBlame()
            }
            if module == .languageSupport { languageActivationTask?.cancel() }
        } else if module == .languageSupport {
            activateLanguageForContext()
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

    var showsMarkdownPreview: Bool { !showingDiff && markdownPreviewView != nil }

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

    private func presentMarkdownPreview(_ preview: NSView?) {
        guard markdownPreviewView !== preview else { return }
        var previewHadFocus = false
        if let old = markdownPreviewView {
            previewHadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: old) == true
            sourceSplit.removeArrangedSubview(old)
            old.removeFromSuperview()
        }
        markdownPreviewView = preview
        if let preview {
            let bounds = sourceSplit.bounds
            let divider = sourceSplit.dividerThickness
            let halfWidth = max(0, (bounds.width - divider) / 2)
            preview.frame = NSRect(x: halfWidth + divider, y: 0, width: halfWidth, height: bounds.height)
            sourceSplit.addArrangedSubview(preview)
            sourceSplit.setHoldingPriority(.defaultLow, forSubviewAt: 1)
            sourceSplit.adjustSubviews()
            sourceSplit.setPosition(halfWidth, ofDividerAt: 0)
        } else {
            sourceSplit.adjustSubviews()
        }
        if previewHadFocus, !showingDiff { editorVC.focus() }
    }

    var canToggleGitBlame: Bool {
        settings.isEnabled(.sourceControl) && !showingDiff && documents.activeDocument?.fileURL != nil
    }

    func toggleGitBlame() {
        guard showsGitBlame || canToggleGitBlame else { return }
        showsGitBlame.toggle()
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
                    NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    // MARK: - Diff tab

    private func presentDiff(_ title: String, viewer: DiffViewerViewController) {
        if diffViewer !== viewer {
            diffViewer?.view.removeFromSuperview()
            diffViewer = viewer
            viewer.view.frame = editorHost.bounds
            viewer.view.autoresizingMask = [.width, .height]
            editorHost.addSubview(viewer.view)
        }
        diffTitle = title
        setDiffVisible(true)
        rebuildTabs()
    }

    private func dismissDiff(_ viewer: DiffViewerViewController) {
        guard diffViewer === viewer else { return }
        viewer.view.removeFromSuperview()
        diffViewer = nil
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
        sourceSplit.isHidden = visible
        diffViewer?.view.isHidden = !visible
        tabBar.selectTab(id: selectedTab)
        if !visible { editorVC.focus() }
    }

    private var selectedTab: TabID? {
        showingDiff ? .diff : documents.activeDocumentID.map(TabID.document)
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
        do {
            let document = try documents.openFile(url: url, inNewTab: true)
            setDiffVisible(false)
            RecentItems.addFile(url)
            guard !editorVC.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview) else { return }
            searchNavigationTask = Task { [weak self, documents] in
                await documents.refreshFileFromDisk(id: document.id)
                guard !Task.isCancelled, let self, documents.activeDocumentID == document.id, !self.showingDiff,
                      !self.editorVC.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview),
                      let window = self.window else { return }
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
        guard sidebarHost.isHidden || splitView.isSubviewCollapsed(sidebarHost) else { return }
        sidebarManuallyCollapsed = false
        sidebarHost.isHidden = false
        splitView.adjustSubviews()
        splitView.setPosition(sidebarWidth, ofDividerAt: 0)
        updateTabBarFrame()
    }

    func toggleSidebar() {
        if sidebarHost.isHidden || splitView.isSubviewCollapsed(sidebarHost) {
            revealSidebar()
            if currentPanel == .outline { languageSupport?.refreshOutline() }
        } else {
            sidebarWidth = sidebarHost.frame.width
            sidebarManuallyCollapsed = true
            splitView.setPosition(0, ofDividerAt: 0)
            sidebarHost.isHidden = true
        }
        updateTabBarFrame()
    }

    func showFind() {
        setDiffVisible(false)
        guard let cv = window?.contentView else { return }
        let tabH: CGFloat = 32
        let findH: CGFloat = 34
        let statusH: CGFloat = 24
        findBar.isHidden = false
        findBar.frame = NSRect(x: 0, y: cv.bounds.height - tabH - findH, width: cv.bounds.width, height: findH)
        splitView.frame = NSRect(x: 0, y: statusH, width: cv.bounds.width, height: cv.bounds.height - tabH - findH - statusH)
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
            guard r == .alertFirstButtonReturn, let ln = Int(input.stringValue) else { return }
            self?.editorVC.goToLine(ln)
        }
    }

    func showQuickOpen() {
        guard let w = window else { return }
        guard workspace.rootURL != nil else {
            let a = NSAlert()
            a.messageText = "No Folder Open"
            a.informativeText = "Open a folder first (Cmd+Option+O) to use Quick Open."
            a.addButton(withTitle: "OK")
            a.beginSheetModal(for: w, completionHandler: nil)
            return
        }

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
            activateLanguageForContext()
            if showsGitBlame { refreshGitBlame() }
        case .documentOpened, .documentClosed:
            rebuildTabs()
        case .activeDocumentChanged:
            prefersGoWorkspace = false
            let document = documents.activeDocument
            tabBar.selectTab(id: selectedTab)
            statusBar.updateLanguage(document?.language ?? .plainText)
            window?.title = "LiteEdit — \(document?.displayName ?? "Untitled")"
            if let url = document?.fileURL { sidebarVC.revealFile(url) }
            activateLanguageForContext()
            if showsGitBlame { refreshGitBlame() }
        case let .documentContentChanged(id, _):
            if let document = documents.document(id: id) { tabBar.updateTab(tabItem(document)) }
            if showsGitBlame, id == documents.activeDocumentID { refreshGitBlame(after: .milliseconds(250)) }
        case let .documentSaved(id, _, _):
            guard let document = documents.document(id: id) else { return }
            tabBar.updateTab(tabItem(document))
            if id == documents.activeDocumentID {
                statusBar.updateLanguage(document.language)
                window?.title = "LiteEdit — \(document.displayName)"
                activateLanguageForContext()
                if showsGitBlame { refreshGitBlame() }
            }
        case .repositoryCheckout, .repositoryCommitted:
            if showsGitBlame { refreshGitBlame() }
        case let .moduleSettingsChanged(change):
            handleSettingsChange(change)
        default:
            break
        }
    }

    private func tabItem(_ document: Document) -> TabItem {
        TabItem(id: .document(document.id), title: document.displayName, isModified: document.isModified)
    }

    // MARK: - NSSplitViewDelegate

    func splitView(_ sv: NSSplitView, constrainMinCoordinate pos: CGFloat, ofSubviewAt idx: Int) -> CGFloat {
        idx == 0 ? 150 : pos
    }

    func splitView(_ sv: NSSplitView, constrainMaxCoordinate pos: CGFloat, ofSubviewAt idx: Int) -> CGFloat {
        idx == 0 ? sv.bounds.width - 400 : pos
    }

    func splitView(_ sv: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === sidebarHost && sidebarManuallyCollapsed
    }

    func splitView(_ sv: NSSplitView, shouldCollapseSubview subview: NSView, forDoubleClickOnDividerAt dividerIndex: Int) -> Bool {
        if subview === sidebarHost {
            sidebarWidth = sidebarHost.frame.width
            sidebarManuallyCollapsed = true
            return true
        }
        return false
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        updateTabBarFrame()
    }

    // MARK: - EditorViewControllerDelegate

    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int) {
        statusBar.updateCursor(line: line, col: col)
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
        _ = editorVC.findNext(text, caseSensitive: caseSensitive, regex: regex)
    }
    func findBarPrev(_ text: String, caseSensitive: Bool, regex: Bool) {
        _ = editorVC.findPrev(text, caseSensitive: caseSensitive, regex: regex)
    }
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool) {
        _ = editorVC.replaceCurrent(search, with: replacement, caseSensitive: caseSensitive)
    }
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool) {
        _ = editorVC.replaceAll(search, with: replacement, caseSensitive: caseSensitive)
    }
    func findBarDismissed() {
        guard let cv = window?.contentView else { return }
        let tabH: CGFloat = 32
        let statusH: CGFloat = 24
        findBar.isHidden = true
        findBar.frame.size.height = 0
        splitView.frame = NSRect(x: 0, y: statusH, width: cv.bounds.width, height: cv.bounds.height - tabH - statusH)
        editorVC.focus()
    }
    func findBarMatchCount(_ text: String, caseSensitive: Bool) -> Int {
        editorVC.matchCount(text, caseSensitive: caseSensitive)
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
