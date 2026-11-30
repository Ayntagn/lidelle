import AppKit
import LiteEditCore
import LiteEditEditor

final class WindowCoordinator: NSWindowController,
    NSSplitViewDelegate,
    EditorViewControllerDelegate,
    TabBarViewDelegate,
    SidebarDelegate,
    FindBarDelegate,
    QuickOpenDelegate
{
    private var splitView: NSSplitView!
    private var sidebarVC: SidebarViewController!
    private var tabBar: TabBarView!
    private var findBar: FindBarView!
    private var editorVC: EditorViewController!
    private var statusBar: StatusBarView!

    private var quickOpen: QuickOpenPanel?
    private var keyMonitor: Any?

    private let documents: DocumentStore
    private let workspace: WorkspaceService
    private let commands: CommandRegistry
    let modules: ModuleRegistry
    private let sessions = SessionStore()
    private var sidebarManuallyCollapsed = false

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
        modules = ModuleRegistry(context: ModuleContext(
            workspace: workspace, documents: documents, commands: commands,
            panels: PanelRegistry(), events: events))
        super.init(window: w)
        buildUI(events: events)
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
            guard let self = self else { return event }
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
        let sideView = sidebarVC.view
        sideView.setFrameSize(NSSize(width: 220, height: splitView.bounds.height))

        editorVC = EditorViewController(documents: documents, events: events)
        editorVC.delegate = self
        let editorView = editorVC.view
        editorView.setFrameSize(NSSize(width: splitView.bounds.width - 221, height: splitView.bounds.height))

        splitView.addSubview(sideView)
        splitView.addSubview(editorView)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        updateTabBarFrame()

        DispatchQueue.main.async { [weak self] in
            self?.splitView.setPosition(220, ofDividerAt: 0)
        }
    }

    private func updateTabBarFrame() {
        guard let cv = window?.contentView else { return }
        let tabH: CGFloat = 32
        let editorX: CGFloat
        if sidebarVC.view.isHidden {
            editorX = 0
        } else {
            editorX = sidebarVC.view.frame.width + splitView.dividerThickness
        }
        tabBar.frame = NSRect(
            x: editorX,
            y: cv.bounds.height - tabH,
            width: cv.bounds.width - editorX,
            height: tabH
        )
    }

    // MARK: - Documents

    func newDocument() {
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
            RecentItems.addFile(url)
            if opened.id == previous { sidebarVC.revealFile(url) }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func saveDocument() {
        guard let document = documents.activeDocument else { return }
        if document.fileURL == nil {
            saveAs(id: document.id)
        } else {
            _ = save(id: document.id)
        }
    }

    func saveDocumentAs() {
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
        sidebarManuallyCollapsed = false
        sidebarVC.view.isHidden = false
        splitView.adjustSubviews()
        splitView.setPosition(220, ofDividerAt: 0)
        sidebarVC.openFolder(url)
    }

    func toggleSidebar() {
        if sidebarVC.view.isHidden || splitView.isSubviewCollapsed(sidebarVC.view) {
            sidebarManuallyCollapsed = false
            sidebarVC.view.isHidden = false
            splitView.adjustSubviews()
            splitView.setPosition(220, ofDividerAt: 0)
        } else {
            sidebarManuallyCollapsed = true
            splitView.setPosition(0, ofDividerAt: 0)
            sidebarVC.view.isHidden = true
        }
        updateTabBarFrame()
    }

    func showFind() {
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
            a.informativeText = "Open a folder first (Cmd+Shift+O) to use Quick Open."
            a.addButton(withTitle: "OK")
            a.beginSheetModal(for: w, completionHandler: nil)
            return
        }

        if let qo = quickOpen, qo.isVisible {
            qo.orderOut(nil)
            w.removeChildWindow(qo)
            editorVC.focus()
            return
        }

        if quickOpen == nil {
            quickOpen = QuickOpenPanel(relativeTo: w, workspace: workspace)
            quickOpen?.quickOpenDelegate = self
        } else {
            let panelW: CGFloat = 520
            let panelH: CGFloat = 340
            let x = w.frame.midX - panelW / 2
            let y = w.frame.maxY - panelH - 60
            quickOpen?.setFrame(NSRect(x: x, y: y, width: panelW, height: panelH), display: false)
        }
        workspace.refreshFileIndex()
        quickOpen?.activate()
        w.addChildWindow(quickOpen!, ordered: .above)
        quickOpen?.makeKeyAndOrderFront(nil)
    }

    // MARK: - QuickOpenDelegate

    func quickOpenDidSelectFile(_ url: URL) {
        openFile(url)
    }

    func quickOpenDismissed() {
        if let qo = quickOpen { window?.removeChildWindow(qo) }
        editorVC.focus()
    }

    // MARK: - Store events

    private func handle(_ event: EditorEvent) {
        switch event {
        case let .workspaceOpened(url):
            showSidebarAndOpen(url)
        case .documentOpened, .documentClosed:
            tabBar.setTabs(documents.documents.map(tabItem), selectedID: documents.activeDocumentID)
        case .activeDocumentChanged:
            let document = documents.activeDocument
            tabBar.selectTab(id: document?.id)
            statusBar.updateLanguage(document?.language ?? .plainText)
            window?.title = "LiteEdit — \(document?.displayName ?? "Untitled")"
            if let url = document?.fileURL { sidebarVC.revealFile(url) }
        case let .documentContentChanged(id, _):
            if let document = documents.document(id: id) { tabBar.updateTab(tabItem(document)) }
        case let .documentSaved(id, _, _):
            guard let document = documents.document(id: id) else { return }
            tabBar.updateTab(tabItem(document))
            if id == documents.activeDocumentID {
                statusBar.updateLanguage(document.language)
                window?.title = "LiteEdit — \(document.displayName)"
            }
        default:
            break
        }
    }

    private func tabItem(_ document: Document) -> TabItem {
        TabItem(id: document.id, title: document.displayName, isModified: document.isModified)
    }

    // MARK: - NSSplitViewDelegate

    func splitView(_ sv: NSSplitView, constrainMinCoordinate pos: CGFloat, ofSubviewAt idx: Int) -> CGFloat {
        idx == 0 ? 150 : pos
    }

    func splitView(_ sv: NSSplitView, constrainMaxCoordinate pos: CGFloat, ofSubviewAt idx: Int) -> CGFloat {
        idx == 0 ? sv.bounds.width - 400 : pos
    }

    func splitView(_ sv: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === sidebarVC.view && sidebarManuallyCollapsed
    }

    func splitView(_ sv: NSSplitView, shouldCollapseSubview subview: NSView, forDoubleClickOnDividerAt dividerIndex: Int) -> Bool {
        if subview === sidebarVC.view {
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

    func tabBarDidSelectTab(id: DocumentID) {
        documents.selectDocument(id: id)
    }

    func tabBarDidCloseTab(id: DocumentID) {
        requestClose(id: id)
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
