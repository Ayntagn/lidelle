import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

final class SplitContainerViewController: NSViewController {
    static let minimumPaneSize = NSSize(width: 200, height: 120)
    private let makePane: (PaneID) -> EditorPaneViewController
    private(set) var panes: [PaneID: EditorPaneViewController] = [:]
    private var branches: [[Int]: EditorSplitView] = [:]
    private var rootView: NSView?
    private(set) var minimumContentSize = minimumPaneSize
    var onRatioChanged: (([Int], Double) -> Void)?

    init(makePane: @escaping (PaneID) -> EditorPaneViewController) {
        self.makePane = makePane
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = AppearanceBackgroundView(fillColor: .separatorColor)
    }

    func reconcile(_ tree: EditorPaneTree) {
        let ids = Set(tree.allPanes.map(\.id))
        let responder = view.window?.firstResponder as? NSView
        let retainedResponder = responder.flatMap { responder in
            panes.values.contains { ids.contains($0.id) && responder.isDescendant(of: $0.view) }
                ? responder : nil
        }
        let oldBranches = branches
        var nextBranches: [[Int]: EditorSplitView] = [:]

        func build(_ node: EditorLayoutNode, path: [Int]) -> (view: NSView, minimum: NSSize) {
            switch node {
            case let .leaf(state):
                let pane: EditorPaneViewController
                if let existing = panes[state.id] {
                    pane = existing
                } else {
                    pane = makePane(state.id)
                    panes[state.id] = pane
                    addChild(pane)
                }
                return (pane.view, Self.minimumPaneSize)
            case let .split(axis, ratio, children):
                let first = build(children[0], path: path + [0])
                let second = build(children[1], path: path + [1])
                let split = oldBranches[path].flatMap { $0.axis == axis ? $0 : nil } ?? EditorSplitView(axis: axis)
                nextBranches[path] = split
                split.onRatioChanged = { [weak self] ratio in self?.onRatioChanged?(path, ratio) }
                split.configure(first: first, second: second, ratio: ratio)
                let d = split.dividerThickness
                let minimum = axis == .sideBySide
                    ? NSSize(width: first.minimum.width + d + second.minimum.width,
                             height: max(first.minimum.height, second.minimum.height))
                    : NSSize(width: max(first.minimum.width, second.minimum.width),
                             height: first.minimum.height + d + second.minimum.height)
                return (split, minimum)
            }
        }

        let root = build(tree.root, path: [])
        minimumContentSize = root.minimum
        branches = nextBranches
        if root.view.superview !== view {
            rootView.flatMap { $0.superview === view ? $0 : nil }?.removeFromSuperview()
            root.view.removeFromSuperview()
            root.view.frame = view.bounds
            root.view.autoresizingMask = [.width, .height]
            view.addSubview(root.view)
        }
        rootView = root.view
        for id in panes.keys.filter({ !ids.contains($0) }) {
            guard let pane = panes.removeValue(forKey: id) else { continue }
            pane.editor.detachDocument()
            pane.view.removeFromSuperview()
            pane.removeFromParent()
        }
        view.layoutSubtreeIfNeeded()
        if let retainedResponder, retainedResponder.window === view.window,
           view.window?.firstResponder !== retainedResponder {
            view.window?.makeFirstResponder(retainedResponder)
        }
    }

    func canSplit(_ paneID: PaneID, axis: SplitAxis) -> Bool {
        guard let pane = panes[paneID], !pane.view.bounds.isEmpty else { return false }
        let leaf = Self.minimumPaneSize
        switch axis {
        case .sideBySide: return pane.view.bounds.width >= 2 * leaf.width + 1
        case .stacked: return pane.view.bounds.height >= 2 * leaf.height + 1
        }
    }
}

private final class EditorSplitView: NSSplitView, NSSplitViewDelegate {
    let axis: SplitAxis
    var onRatioChanged: ((Double) -> Void)?
    private var ratio: Double = 0.5
    private var minimums: [NSSize] = []
    private var dragging = false

    init(axis: SplitAxis) {
        self.axis = axis
        super.init(frame: .zero)
        isVertical = axis == .sideBySide
        dividerStyle = .thin
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func configure(first: (view: NSView, minimum: NSSize), second: (view: NSView, minimum: NSSize), ratio: Double) {
        self.ratio = ratio
        minimums = [first.minimum, second.minimum]
        if subviews.count != 2 || subviews[0] !== first.view || subviews[1] !== second.view {
            let old = subviews
            for child in old { child.removeFromSuperview() }
            addArrangedSubview(first.view)
            addArrangedSubview(second.view)
        }
        applyRatio()
    }

    private var available: CGFloat { max(0, (isVertical ? bounds.width : bounds.height) - dividerThickness) }

    private func minimum(at index: Int) -> CGFloat {
        guard minimums.indices.contains(index) else { return 0 }
        return isVertical ? minimums[index].width : minimums[index].height
    }

    private func applyRatio() {
        guard subviews.count == 2, !dragging else { return }
        let total = available
        let limits = dividerLimits
        let first = min(max((total * ratio).rounded(), limits.lowerBound), limits.upperBound)
        let remainder = max(0, total - first)
        if isVertical {
            subviews[0].frame = NSRect(x: 0, y: 0, width: first, height: bounds.height)
            subviews[1].frame = NSRect(x: first + dividerThickness, y: 0, width: remainder, height: bounds.height)
        } else {
            subviews[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: first)
            subviews[1].frame = NSRect(x: 0, y: first + dividerThickness, width: bounds.width, height: remainder)
        }
        needsDisplay = true
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        applyRatio()
    }

    private var dividerLimits: ClosedRange<CGFloat> {
        let total = available
        let first = minimum(at: 0)
        let second = minimum(at: 1)
        guard total >= first + second else {
            let position = (total * first / max(1, first + second)).rounded()
            return position...position
        }
        let maximum = total - second
        let lower = min(maximum, max(first, total * 0.15))
        let upper = max(lower, min(maximum, total * 0.85))
        return lower...upper
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerLimits.lowerBound
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerLimits.upperBound
    }

    override func mouseDown(with event: NSEvent) {
        let initial = dividerPosition
        dragging = true
        super.mouseDown(with: event)
        dragging = false
        let final = dividerPosition
        guard final != initial, available > 0 else { return }
        onRatioChanged?(Double(final / available))
    }

    private var dividerPosition: CGFloat {
        guard let first = subviews.first else { return 0 }
        return isVertical ? first.frame.maxX : first.frame.maxY
    }
}
