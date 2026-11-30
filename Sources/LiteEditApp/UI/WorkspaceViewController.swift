import AppKit
import LiteEditCore
import LiteEditEditor

final class WorkspaceViewController: NSViewController {
    let findBar = FindBarView()
    let statusBar = StatusBarView()
    let drawerItem: NSSplitViewItem
    let splitContainer: SplitContainerViewController
    var tabBar: TabBarView { focusedPane.tabBar }
    var breadcrumbs: BreadcrumbBarView { focusedPane.breadcrumbs }
    var focusedPane: EditorPaneViewController { splitContainer.panes[focusedPaneID]! }

    private let utilitySplit = NSSplitViewController()
    private let editorHost = NSViewController()
    private let sourceItem: NSSplitViewItem
    private var focusedPaneID: PaneID
    private var findBarHeight: NSLayoutConstraint!

    init(tree: EditorPaneTree, drawer: BottomDrawerViewController,
         makePane: @escaping (PaneID) -> EditorPaneViewController) {
        focusedPaneID = tree.focusedPaneID
        splitContainer = SplitContainerViewController(makePane: makePane)
        drawerItem = NSSplitViewItem(viewController: drawer)
        sourceItem = NSSplitViewItem(viewController: editorHost)
        super.init(nibName: nil, bundle: nil)

        editorHost.view = AppearanceBackgroundView(fillColor: Theme.background)
        editorHost.addChild(splitContainer)
        let center = splitContainer.view
        center.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        editorHost.view.addSubview(center)
        editorHost.view.addSubview(statusBar)
        NSLayoutConstraint.activate([
            center.topAnchor.constraint(equalTo: editorHost.view.topAnchor),
            center.leadingAnchor.constraint(equalTo: editorHost.view.leadingAnchor),
            center.trailingAnchor.constraint(equalTo: editorHost.view.trailingAnchor),
            center.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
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
        self.init(tree: tree, drawer: drawer) { EditorPaneViewController(id: $0, editor: editor, workspace: workspace) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = AppearanceBackgroundView(fillColor: Theme.background)
        let safeArea = view.safeAreaLayoutGuide
        findBar.isHidden = true
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        findBar.onHeightChange = { [weak self] height in
            guard let self, !self.findBar.isHidden else { return }
            self.findBarHeight.constant = height
        }

        let split = utilitySplit.view
        for child in [findBar, split] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: safeArea.topAnchor),
            findBarHeight,
            split.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            split.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
        ])
    }

    func reconcile(_ tree: EditorPaneTree) {
        focusedPaneID = tree.focusedPaneID
        splitContainer.reconcile(tree)
        sourceItem.minimumThickness = splitContainer.minimumContentSize.height + 24
        updateFocus(tree.focusedPaneID)
    }

    func updateFocus(_ id: PaneID) {
        focusedPaneID = id
        let multiplePanes = splitContainer.panes.count > 1
        for pane in splitContainer.panes.values {
            pane.tabBar.setPaneFocused(multiplePanes && pane.id == id)
        }
    }

    func setFindBarVisible(_ visible: Bool) {
        findBarHeight.constant = visible ? findBar.intrinsicContentSize.height : 0
        findBar.isHidden = !visible
    }

    func setDrawerVisible(_ visible: Bool) {
        drawerItem.isCollapsed = !visible
    }

    func setMarkdownPreview(_ preview: MarkdownPreviewViewController?) {
        focusedPane.setMarkdownPreview(preview)
    }

    func addDiff(_ diff: DiffViewerViewController) { focusedPane.addDiff(diff) }
    func removeDiff(_ diff: DiffViewerViewController) { (diff.parent as? EditorPaneViewController)?.removeDiff(diff) }
    func setDiffVisible(_ visible: Bool) { focusedPane.setDiffVisible(visible) }
}
