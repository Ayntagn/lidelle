import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

final class WorkspaceViewController: NSViewController {
    let findBar = FindBarView()
    let findSurface = GlassSurfaceView(material: .hudWindow, cornerRadius: 11)
    let statusBar = StatusBarView()
    let drawerItem: NSSplitViewItem
    let splitContainer: SplitContainerViewController
    let editorBackdrop = NSVisualEffectView()
    let editorScrim = AppearanceBackgroundView(fillColor: Theme.background)
    var tabBar: TabBarView { focusedPane.tabBar }
    var breadcrumbs: BreadcrumbBarView { focusedPane.breadcrumbs }
    var focusedPane: EditorPaneViewController { splitContainer.panes[focusedPaneID]! }

    private let utilitySplit = NSSplitViewController()
    private let editorHost = NSViewController()
    private let sourceItem: NSSplitViewItem
    private let themeManager: ThemeManager
    private var focusedPaneID: PaneID
    private var welcome: WelcomeView?
    var showsWelcome: Bool { welcome?.isHidden == false }

    init(tree: EditorPaneTree, drawer: BottomDrawerViewController, themeManager: ThemeManager,
         makePane: @escaping (PaneID) -> EditorPaneViewController) {
        self.themeManager = themeManager
        focusedPaneID = tree.focusedPaneID
        splitContainer = SplitContainerViewController(makePane: makePane)
        drawerItem = NSSplitViewItem(viewController: drawer)
        sourceItem = NSSplitViewItem(viewController: editorHost)
        super.init(nibName: nil, bundle: nil)

        editorHost.view = NSView()
        editorHost.addChild(splitContainer)
        let center = splitContainer.view
        editorBackdrop.material = .underWindowBackground
        editorBackdrop.blendingMode = .behindWindow
        editorBackdrop.state = .followsWindowActiveState
        editorBackdrop.isHidden = true
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        editorHost.view.addSubview(statusBar)
        for layer in [editorBackdrop, editorScrim, center] {
            layer.translatesAutoresizingMaskIntoConstraints = false
            editorHost.view.addSubview(layer)
            NSLayoutConstraint.activate([
                layer.topAnchor.constraint(equalTo: editorHost.view.topAnchor),
                layer.leadingAnchor.constraint(equalTo: editorHost.view.leadingAnchor),
                layer.trailingAnchor.constraint(equalTo: editorHost.view.trailingAnchor),
                layer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            statusBar.leadingAnchor.constraint(equalTo: editorHost.view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: editorHost.view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: editorHost.view.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])

        utilitySplit.splitView.isVertical = false
        utilitySplit.splitView.dividerStyle = .thin
        drawerItem.canCollapse = true
        drawerItem.isCollapsed = true
        drawerItem.minimumThickness = 100
        drawerItem.preferredThicknessFraction = 0.27
        drawerItem.holdingPriority = .defaultHigh
        drawerItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        utilitySplit.addSplitViewItem(sourceItem)
        utilitySplit.addSplitViewItem(drawerItem)
        addChild(utilitySplit)

        findSurface.isHidden = true
        findBar.isHidden = true
        let findContent = findSurface.contentView
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findContent.addSubview(findBar)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: findContent.topAnchor),
            findBar.leadingAnchor.constraint(equalTo: findContent.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: findContent.trailingAnchor),
            findBar.bottomAnchor.constraint(equalTo: findContent.bottomAnchor),
        ])
        findBar.onHeightChange = { [weak self] height in
            guard let self, !self.findSurface.isHidden else { return }
            self.focusedPane.mountFindSurface(self.findSurface, height: height)
        }
        reconcile(tree)
    }

    convenience init(editor: EditorViewController, drawer: BottomDrawerViewController, workspace: WorkspaceService) {
        let id = PaneID()
        let tree = EditorPaneTree(root: .leaf(PaneState(id: id, tabs: [], activeTabID: nil)), focusedPaneID: id)
        let manager = editor.themeManager ?? ThemeManager(settings: ModuleSettingsStore(), catalog: ThemeCatalog())
        self.init(tree: tree, drawer: drawer, themeManager: manager) {
            EditorPaneViewController(id: $0, editor: editor, workspace: workspace)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let background = AppearanceBackgroundView(fillColor: Theme.background)
        view = background
        background.onAppearanceChange = { [weak self] in self?.refreshAppearance() }
        let safeArea = view.safeAreaLayoutGuide
        let split = utilitySplit.view
        split.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            split.topAnchor.constraint(equalTo: safeArea.topAnchor),
            split.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
        ])
        refreshAppearance()
    }

    func reconcile(_ tree: EditorPaneTree) {
        focusedPaneID = tree.focusedPaneID
        splitContainer.reconcile(tree)
        sourceItem.minimumThickness = splitContainer.minimumContentSize.height + 24
        updateFocus(tree.focusedPaneID)
        refreshAppearance()
    }

    func updateFocus(_ id: PaneID) {
        focusedPaneID = id
        let multiplePanes = splitContainer.panes.count > 1
        for pane in splitContainer.panes.values {
            pane.tabBar.setPaneFocused(multiplePanes && pane.id == id)
        }
        if !findSurface.isHidden { mountFindSurface() }
    }

    func setFindBarVisible(_ visible: Bool) {
        if visible { mountFindSurface() }
        findSurface.isHidden = !visible
        findBar.isHidden = !visible
        if visible { findBar.refreshCount() }
    }

    private func mountFindSurface() {
        focusedPane.mountFindSurface(findSurface, height: findBar.intrinsicContentSize.height)
    }

    func refreshAppearance() {
        let appearance = isViewLoaded ? view.effectiveAppearance : editorHost.view.effectiveAppearance
        let palette = themeManager.palette(for: appearance)
        let translucent = themeManager.usesTranslucentEditor
        editorBackdrop.isHidden = !translucent
        editorScrim.fillColor = palette.background.withAlphaComponent(themeManager.effectiveScrimOpacity(for: appearance))
        if isViewLoaded { (view as? AppearanceBackgroundView)?.fillColor = translucent ? .clear : palette.background }
        (splitContainer.view as? AppearanceBackgroundView)?.fillColor = .clear
        for pane in splitContainer.panes.values { pane.applyPalette(palette, translucent: translucent) }
        findSurface.surfaceMode = themeManager.surfaceMode
        welcome?.surfaceMode = themeManager.surfaceMode
    }

    func showWelcome(projects: [URL], canReturn: Bool, onAction: @escaping (WelcomeView.Action) -> Void) {
        let canvas = welcome ?? mountWelcome()
        canvas.onAction = onAction
        canvas.update(projects: projects, canReturn: canReturn)
        canvas.isHidden = false
        splitContainer.view.isHidden = true
    }

    func hideWelcome() {
        welcome?.isHidden = true
        splitContainer.view.isHidden = false
    }

    func focusWelcome() {
        if let welcome, showsWelcome { welcome.window?.makeFirstResponder(welcome.openFolderButton) }
    }

    private func mountWelcome() -> WelcomeView {
        let canvas = WelcomeView()
        canvas.surfaceMode = themeManager.surfaceMode
        canvas.translatesAutoresizingMaskIntoConstraints = false
        let host = editorHost.view
        host.addSubview(canvas)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: host.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ])
        welcome = canvas
        return canvas
    }

    func setDrawerVisible(_ visible: Bool) {
        drawerItem.isCollapsed = !visible
    }

    func setMarkdownPreview(_ preview: NSViewController?) {
        focusedPane.setMarkdownPreview(preview)
    }

    func addDiff(_ diff: DiffViewerViewController) { focusedPane.addDiff(diff) }
    func removeDiff(_ diff: DiffViewerViewController) { (diff.parent as? EditorPaneViewController)?.removeDiff(diff) }
    func setDiffVisible(_ visible: Bool) { focusedPane.setDiffVisible(visible) }
}
