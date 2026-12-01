import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

final class WorkspaceViewController: NSViewController {
    private(set) var findBar: FindBarView?
    private(set) var findSurface: GlassSurfaceView?
    weak var findBarDelegate: FindBarDelegate?
    var onAppearanceChange: (() -> Void)?
    var isFindVisible: Bool { findSurface != nil }
    let statusBar = StatusBarView()
    let drawerItem: NSSplitViewItem
    let splitContainer: SplitContainerViewController
    private(set) var editorBackdrop: NSVisualEffectView?
    private(set) var editorScrim: AppearanceBackgroundView?
    var tabBar: TabBarView { focusedPane.tabBar }
    var breadcrumbs: BreadcrumbBarView { focusedPane.breadcrumbs }
    var focusedPane: EditorPaneViewController { splitContainer.panes[focusedPaneID]! }

    private let utilitySplit = NSSplitViewController()
    private let editorHost = NSViewController()
    private let sourceItem: NSSplitViewItem
    var minimumEditorHeight: CGFloat { sourceItem.minimumThickness }
    var drawerDividerThickness: CGFloat { utilitySplit.splitView.dividerThickness }
    private let themeManager: ThemeManager
    private var focusedPaneID: PaneID
    private weak var mountedFindPane: EditorPaneViewController?
    private var waitingForFindComposition = false
    private var deferredPaneChange: (() -> Void)?
    private var welcome: WelcomeView?
    var showsWelcome: Bool { welcome != nil }

    init(tree: EditorPaneTree, drawer: NSViewController, themeManager: ThemeManager,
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
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        editorHost.view.addSubview(statusBar)
        editorHost.view.addSubview(center)
        constrainEditorSurface(center)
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
        background.onAppearanceChange = { [weak self] in
            self?.refreshAppearance()
            self?.onAppearanceChange?()
        }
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
        let window = findSurface?.window
        let focus = findFocus
        focusedPaneID = tree.focusedPaneID
        splitContainer.reconcile(tree)
        sourceItem.minimumThickness = splitContainer.minimumContentSize.height + 24
        updateFocus(tree.focusedPaneID)
        if let window, focus?.isComposing != true { focus?.restore(in: window) }
        refreshAppearance()
    }

    func updateFocus(_ id: PaneID) {
        focusedPaneID = id
        let multiplePanes = splitContainer.panes.count > 1
        for pane in splitContainer.panes.values {
            pane.tabBar.setPaneFocused(multiplePanes && pane.id == id)
        }
        mountFindSurface()
    }

    func setFindBarVisible(_ visible: Bool) {
        if visible {
            let opening = findSurface == nil
            if opening { installFindSurface() }
            mountFindSurface()
            if opening { mountedFindPane?.editor.notifyViewportOcclusionChanged() }
            findBar?.refreshCount()
        } else if let surface = findSurface {
            if let window = surface.window, findHasFocus {
                if let input = window.firstResponder as? NSTextView, input.hasMarkedText() { input.unmarkText() }
                window.makeFirstResponder(nil)
            }
            findSurface = nil
            findBar?.removeFromSuperview()
            surface.removeFromSuperview()
            mountedFindPane?.unmountFindSurface()
            mountedFindPane?.editor.notifyViewportOcclusionChanged()
            mountedFindPane = nil
        }
    }

    private func installFindSurface() {
        let bar = findBar ?? FindBarView()
        findBar = bar
        bar.delegate = findBarDelegate
        bar.onHeightChange = { [weak self] _ in self?.mountFindSurface() }
        let surface = GlassSurfaceView(material: .hudWindow, cornerRadius: 11)
        surface.surfaceMode = themeManager.surfaceMode
        surface.clipsToBounds = true
        let content = surface.contentView
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        findSurface = surface
    }

    private var findFocus: FieldEditorFocus? {
        guard let findSurface, let window = findSurface.window else { return nil }
        return FieldEditorFocus.capture(in: window, within: findSurface)
    }

    var findHasFocus: Bool { findFocus != nil }

    func deferPaneChangeDuringFindComposition(_ change: @escaping () -> Void) -> Bool {
        guard findFocus?.isComposing == true else { return false }
        deferredPaneChange = change
        waitForFindComposition()
        return true
    }

    private func waitForFindComposition() {
        guard !waitingForFindComposition else { return }
        waitingForFindComposition = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
            guard let self else { return }
            self.waitingForFindComposition = false
            if self.findFocus?.isComposing == true {
                self.waitForFindComposition()
                return
            }
            self.mountFindSurface()
            let change = self.deferredPaneChange
            self.deferredPaneChange = nil
            change?()
        }
    }

    private func mountFindSurface() {
        guard let findSurface, let findBar else { return }
        let target = focusedPane
        let moving = mountedFindPane !== target
        let window = findSurface.window
        let focus = moving ? findFocus : nil
        if focus?.isComposing == true {
            waitForFindComposition()
            return
        }
        if moving {
            mountedFindPane?.unmountFindSurface()
            mountedFindPane = target
        }
        target.mountFindSurface(findSurface, height: findBar.intrinsicContentSize.height) { [weak findBar] size in
            findBar?.adapt(to: size)
        }
        if let window { focus?.restore(in: window) }
    }

    func refreshAppearance() {
        let appearance = isViewLoaded ? view.effectiveAppearance : editorHost.view.effectiveAppearance
        let palette = themeManager.palette(for: appearance)
        let translucent = themeManager.usesTranslucentEditor
        if isViewLoaded {
            if translucent {
                mountTranslucentEditorSurface()
                editorScrim?.fillColor = palette.background.withAlphaComponent(themeManager.effectiveScrimOpacity(for: appearance))
            } else {
                editorScrim?.removeFromSuperview()
                editorScrim = nil
                editorBackdrop?.removeFromSuperview()
                editorBackdrop = nil
            }
            (view as? AppearanceBackgroundView)?.fillColor = translucent ? .clear : palette.background
        }
        (splitContainer.view as? AppearanceBackgroundView)?.fillColor = .clear
        for pane in splitContainer.panes.values { pane.applyPalette(palette, translucent: translucent) }
        findSurface?.surfaceMode = themeManager.surfaceMode
        welcome?.surfaceMode = themeManager.surfaceMode
    }

    private func constrainEditorSurface(_ surface: NSView) {
        let host = editorHost.view
        surface.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: host.topAnchor),
            surface.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ])
    }

    private func mountTranslucentEditorSurface() {
        guard editorBackdrop == nil else { return }
        let backdrop = NSVisualEffectView()
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .followsWindowActiveState
        let scrim = AppearanceBackgroundView()
        scrim.wantsLayer = true
        editorBackdrop = backdrop
        editorScrim = scrim
        // Extend the material behind the titlebar while the controls stay in the safe area.
        view.addSubview(backdrop, positioned: .below, relativeTo: utilitySplit.view)
        view.addSubview(scrim, positioned: .above, relativeTo: backdrop)
        for surface in [backdrop, scrim] {
            surface.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                surface.topAnchor.constraint(equalTo: view.topAnchor),
                surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
    }

    func showWelcome(projects: [URL], canReturn: Bool, onAction: @escaping (WelcomeView.Action) -> Void) {
        let canvas = welcome ?? mountWelcome()
        canvas.onAction = onAction
        canvas.update(projects: projects, canReturn: canReturn)
        splitContainer.view.isHidden = true
    }

    func hideWelcome() {
        welcome?.removeFromSuperview()
        welcome = nil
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

    func setMarkdownPreview(_ preview: NSViewController?) {
        focusedPane.setMarkdownPreview(preview)
    }

    func addDiff(_ diff: DiffViewerViewController) { focusedPane.addDiff(diff) }
    func removeDiff(_ diff: DiffViewerViewController) { (diff.parent as? EditorPaneViewController)?.removeDiff(diff) }
    func setDiffVisible(_ visible: Bool) { focusedPane.setDiffVisible(visible) }
}
