import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package struct PaneTabDrag: Codable, Equatable {
    package static let pasteboardType = NSPasteboard.PasteboardType("app.liteedit.pane-tab")
    package let workspaceToken: UUID
    package let sourcePaneID: PaneID
    package let tabID: EditorTabID
    package let documentID: DocumentID

    package init(workspaceToken: UUID, sourcePaneID: PaneID, tabID: EditorTabID, documentID: DocumentID) {
        self.workspaceToken = workspaceToken
        self.sourcePaneID = sourcePaneID
        self.tabID = tabID
        self.documentID = documentID
    }

    package static func read(from pasteboard: NSPasteboard) -> Self? {
        guard let data = pasteboard.data(forType: pasteboardType) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    @MainActor package static func wantsCopy(_ sender: NSDraggingInfo) -> Bool {
        let operations = sender.draggingSourceOperationMask
        return operations.contains(.copy)
            && (!operations.contains(.move) || NSEvent.modifierFlags.contains(.option))
    }
}

package final class EditorPaneViewController: NSViewController {
    package let id: PaneID
    package let editor: EditorViewController
    package let tabBar = TabBarView()
    package let breadcrumbs: BreadcrumbBarView
    package var history = NavigationHistory()
    package var showingDiff = false
    package private(set) var mediaPreview: NSViewController?
    package var onDrop: ((PaneTabDrag, DropEdge?, Bool, Bool) -> Bool)?
    private let sourceSplit = NSSplitViewController()
    private let content = PaneDropView()
    package private(set) var diskBanner: DiskChangeBanner?
    private var diskBannerHeight: NSLayoutConstraint?
    private var contentTop: NSLayoutConstraint!
    private var previewItem: NSSplitViewItem?
    private weak var findSurface: NSView?
    private var findSurfaceHeight: CGFloat = 0

    package init(id: PaneID, editor: EditorViewController, workspace: WorkspaceService) {
        self.id = id
        self.editor = editor
        breadcrumbs = BreadcrumbBarView(workspace: workspace)
        super.init(nibName: nil, bundle: nil)
        sourceSplit.splitView.isVertical = true
        sourceSplit.splitView.dividerStyle = .thin
        sourceSplit.addSplitViewItem(NSSplitViewItem(viewController: editor))
        addChild(sourceSplit)
        content.onDrop = { [weak self] drag, edge, copy, perform in
            self?.onDrop?(drag, edge, copy, perform) ?? false
        }
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func loadView() {
        let background = PaneBackgroundView(fillColor: Theme.background)
        view = background
        background.onLayout = { [weak self] in self?.layoutFindSurface() }
        for child in [tabBar, breadcrumbs, content] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        contentTop = content.topAnchor.constraint(equalTo: breadcrumbs.bottomAnchor)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: view.topAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 29),
            breadcrumbs.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            breadcrumbs.heightAnchor.constraint(equalToConstant: 25),
            contentTop,
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        pin(sourceSplit.view)
    }

    package var hasMarkdownPreview: Bool { previewItem != nil }

    package func showDiskState(_ state: DocumentDiskState, onAction: ((DiskChangeBanner.Action) -> Void)? = nil) {
        if state == .current, diskBanner == nil { return }
        _ = view
        let banner: DiskChangeBanner
        if let diskBanner {
            banner = diskBanner
        } else {
            banner = DiskChangeBanner()
            diskBanner = banner
            banner.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(banner)
            contentTop.isActive = false
            let height = banner.heightAnchor.constraint(equalToConstant: 0)
            diskBannerHeight = height
            NSLayoutConstraint.activate([
                banner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                banner.topAnchor.constraint(equalTo: breadcrumbs.bottomAnchor),
                height,
                content.topAnchor.constraint(equalTo: banner.bottomAnchor),
            ])
        }
        let visible = state != .current && !showingDiff
        banner.isHidden = !visible
        diskBannerHeight?.constant = visible ? 31 : 0
        banner.show(state, onAction: onAction)
    }

    package func mountFindSurface(_ surface: NSView, height: CGFloat, onLayout: @escaping (NSSize) -> Void) {
        if surface.superview !== view {
            surface.removeFromSuperview()
            view.addSubview(surface)
        }
        findSurface = surface
        editor.findHUD = surface
        findSurfaceHeight = height
        onFindSurfaceLayout = onLayout
        layoutFindSurface()
    }

    package func unmountFindSurface() {
        editor.findHUD = nil
        findSurface = nil
        onFindSurfaceLayout = nil
    }

    private var onFindSurfaceLayout: ((NSSize) -> Void)?

    private func layoutFindSurface() {
        guard let findSurface, findSurface.superview === view else { return }
        let source = view.convert(editor.view.bounds, from: editor.view)
        let available = content.frame.intersection(source)
        let width = min(380, max(0, available.width - 16))
        // Leave a line of code exposed even when a short leaf also shows a disk banner.
        let rowHeight: CGFloat = available.height < 51 ? 18 : 34
        let desiredHeight = available.height < findSurfaceHeight + 17 ? rowHeight : findSurfaceHeight
        let height = min(desiredHeight, available.height)
        let inset = min(8, max(0, available.height - height - 17))
        let frame = available.isEmpty || width == 0 ? .zero : NSRect(
            x: available.maxX - 8 - width, y: available.maxY - inset - height, width: width, height: height
        )
        if findSurface.frame != frame {
            findSurface.frame = frame
            editor.notifyViewportOcclusionChanged()
        }
        onFindSurfaceLayout?(frame.size)
    }

    package func applyPalette(_ palette: ThemePalette, translucent: Bool) {
        (view as? AppearanceBackgroundView)?.fillColor = translucent ? .clear : palette.background
        breadcrumbs.fillColor = palette.background
        tabBar.applyPalette(palette)
    }

    package func previewContains(_ responder: NSView?) -> Bool {
        guard let responder, let preview = previewItem?.viewController.view else { return false }
        return responder.isDescendant(of: preview)
    }

    package func setMarkdownPreview(_ preview: NSViewController?) {
        if previewItem?.viewController === preview { return }
        if let previewItem { sourceSplit.removeSplitViewItem(previewItem) }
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

    package func removePaneAccessory(_ controller: NSViewController) {
        if previewItem?.viewController === controller { setMarkdownPreview(nil) }
    }

    package func setMediaPreview(_ preview: NSViewController?) {
        guard preview !== mediaPreview else { return }
        if let previous = mediaPreview {
            previous.view.removeFromSuperview()
            previous.removeFromParent()
        }
        mediaPreview = preview
        sourceSplit.view.isHidden = showingDiff || preview != nil
        guard let preview else { return }
        addChild(preview)
        pin(preview.view)
        preview.view.isHidden = showingDiff
    }

    package func addDiff(_ diff: NSViewController) {
        addChild(diff)
        pin(diff.view)
    }

    package func removeDiff(_ diff: NSViewController) {
        diff.view.removeFromSuperview()
        diff.removeFromParent()
    }

    package func setDiffVisible(_ visible: Bool) {
        showingDiff = visible
        sourceSplit.view.isHidden = visible || mediaPreview != nil
        mediaPreview?.view.isHidden = visible
    }

    private func pin(_ child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(child, positioned: .below, relativeTo: content.highlight)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: content.topAnchor),
            child.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            child.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
    }
}

private final class PaneBackgroundView: AppearanceBackgroundView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

private final class PaneDropView: NSView {
    let highlight = DropHighlightView()
    var onDrop: ((PaneTabDrag, DropEdge?, Bool, Bool) -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([PaneTabDrag.pasteboardType])
        addSubview(highlight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let (edge, rect) = zone(at: convert(sender.draggingLocation, from: nil))
        let copy = PaneTabDrag.wantsCopy(sender)
        guard rect.width > 2, rect.height > 2, let drag = PaneTabDrag.read(from: sender.draggingPasteboard),
              onDrop?(drag, edge, copy, false) == true else {
            highlight.isHidden = true
            return []
        }
        highlight.frame = rect.insetBy(dx: 1, dy: 1)
        highlight.isHidden = false
        return copy ? .copy : .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlight.isHidden = true }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        PaneTabDrag.read(from: sender.draggingPasteboard) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlight.isHidden = true
        guard let drag = PaneTabDrag.read(from: sender.draggingPasteboard) else { return false }
        let (edge, _) = zone(at: convert(sender.draggingLocation, from: nil))
        return onDrop?(drag, edge, PaneTabDrag.wantsCopy(sender), true) == true
    }

    private func zone(at point: NSPoint) -> (DropEdge?, NSRect) {
        let xBand = min(66, bounds.width * 0.22)
        let yBand = min(54, bounds.height * 0.22)
        let halfWidth = bounds.width / 2
        let halfHeight = bounds.height / 2
        if point.x < xBand { return (.leading, NSRect(x: 0, y: 0, width: halfWidth, height: bounds.height)) }
        if point.x > bounds.width - xBand {
            return (.trailing, NSRect(x: halfWidth, y: 0, width: halfWidth, height: bounds.height))
        }
        if point.y < yBand { return (.bottom, NSRect(x: 0, y: 0, width: bounds.width, height: halfHeight)) }
        if point.y > bounds.height - yBand {
            return (.top, NSRect(x: 0, y: halfHeight, width: bounds.width, height: halfHeight))
        }
        return (nil, bounds)
    }
}

package final class DropHighlightView: NSView {
    package override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func hitTest(_ point: NSPoint) -> NSView? { nil }

    package override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 1, bounds.height > 1, bounds.intersects(dirtyRect) else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        path.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
        path.stroke()
    }
}
