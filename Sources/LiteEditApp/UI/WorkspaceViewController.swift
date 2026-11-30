import AppKit
import LiteEditCore
import LiteEditEditor

final class WorkspaceViewController: NSViewController {
    let tabBar = TabBarView()
    let breadcrumbs: BreadcrumbBarView
    let findBar = FindBarView()
    let statusBar = StatusBarView()
    let drawerItem: NSSplitViewItem

    private let utilitySplit = NSSplitViewController()
    private let sourceSplit = NSSplitViewController()
    private let editorHost = NSViewController()
    private var previewItem: NSSplitViewItem?
    private var findBarHeight: NSLayoutConstraint!

    init(editor: EditorViewController, drawer: BottomDrawerViewController, workspace: WorkspaceService) {
        breadcrumbs = BreadcrumbBarView(workspace: workspace)
        drawerItem = NSSplitViewItem(viewController: drawer)
        super.init(nibName: nil, bundle: nil)

        sourceSplit.splitView.isVertical = true
        sourceSplit.splitView.dividerStyle = .thin
        sourceSplit.addSplitViewItem(NSSplitViewItem(viewController: editor))

        editorHost.view = AppearanceBackgroundView(fillColor: Theme.background)
        editorHost.addChild(sourceSplit)
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        editorHost.view.addSubview(statusBar)
        NSLayoutConstraint.activate([
            statusBar.leadingAnchor.constraint(equalTo: editorHost.view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: editorHost.view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: editorHost.view.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])
        pinEditor(sourceSplit.view)

        utilitySplit.splitView.isVertical = false
        utilitySplit.splitView.dividerStyle = .thin
        let sourceItem = NSSplitViewItem(viewController: editorHost)
        sourceItem.minimumThickness = 160
        drawerItem.canCollapse = true
        drawerItem.isCollapsed = true
        drawerItem.minimumThickness = 100
        drawerItem.preferredThicknessFraction = 0.27
        drawerItem.holdingPriority = .defaultHigh
        drawerItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        utilitySplit.addSplitViewItem(sourceItem)
        utilitySplit.addSplitViewItem(drawerItem)
        addChild(utilitySplit)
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
        for child in [tabBar, breadcrumbs, findBar, split] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: safeArea.topAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 29),
            breadcrumbs.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            breadcrumbs.heightAnchor.constraint(equalToConstant: 25),
            findBar.topAnchor.constraint(equalTo: breadcrumbs.bottomAnchor),
            findBarHeight,
            split.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            split.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
        ])
    }

    func setFindBarVisible(_ visible: Bool) {
        findBarHeight.constant = visible ? findBar.intrinsicContentSize.height : 0
        findBar.isHidden = !visible
    }

    func setDrawerVisible(_ visible: Bool) {
        drawerItem.isCollapsed = !visible
    }

    func setMarkdownPreview(_ preview: MarkdownPreviewViewController?) {
        if let item = previewItem { sourceSplit.removeSplitViewItem(item) }
        previewItem = nil
        guard let preview else { return }
        let item = NSSplitViewItem(viewController: preview)
        item.preferredThicknessFraction = 0.5
        previewItem = item
        sourceSplit.addSplitViewItem(item)
        let split = sourceSplit.splitView
        split.layoutSubtreeIfNeeded()
        if split.bounds.width > split.dividerThickness {
            split.setPosition((split.bounds.width - split.dividerThickness) / 2, ofDividerAt: 0)
        }
    }

    func addDiff(_ diff: DiffViewerViewController) {
        editorHost.addChild(diff)
        pinEditor(diff.view)
    }

    func removeDiff(_ diff: DiffViewerViewController) {
        diff.view.removeFromSuperview()
        diff.removeFromParent()
    }

    func setDiffVisible(_ visible: Bool) {
        sourceSplit.view.isHidden = visible
    }

    private func pinEditor(_ child: NSView) {
        let container = editorHost.view
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }
}
