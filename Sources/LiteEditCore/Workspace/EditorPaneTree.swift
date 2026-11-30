import Foundation

package struct PaneID: Hashable, Codable, Sendable {
    package let rawValue: UUID

    package init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

package struct EditorTabID: Hashable, Codable, Sendable {
    package let rawValue: UUID

    package init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

package enum SplitAxis: String, Codable, Sendable {
    case sideBySide
    case stacked
}

package enum DropEdge: String, Codable, Sendable {
    case leading
    case trailing
    case top
    case bottom

    package var axis: SplitAxis {
        switch self {
        case .leading, .trailing: return .sideBySide
        case .top, .bottom: return .stacked
        }
    }

    private var insertsFirst: Bool { self == .leading || self == .top }

    fileprivate func ordering(_ existing: EditorLayoutNode, _ inserted: EditorLayoutNode) -> [EditorLayoutNode] {
        insertsFirst ? [inserted, existing] : [existing, inserted]
    }
}

package struct EditorTab: Equatable, Sendable {
    package let id: EditorTabID
    package let documentID: DocumentID

    package init(id: EditorTabID = EditorTabID(), documentID: DocumentID) {
        self.id = id
        self.documentID = documentID
    }
}

package struct PaneState: Equatable, Sendable {
    package let id: PaneID
    package var tabs: [EditorTab]
    package var activeTabID: EditorTabID?

    package init(id: PaneID = PaneID(), tabs: [EditorTab] = [], activeTabID: EditorTabID? = nil) {
        self.id = id
        self.tabs = tabs
        self.activeTabID = activeTabID ?? tabs.first?.id
    }

    package var activeTab: EditorTab? {
        tabs.first { $0.id == activeTabID }
    }

    fileprivate mutating func removeTab(_ tabID: EditorTabID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs.remove(at: index)
        if activeTabID == tabID {
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }
}

package indirect enum EditorLayoutNode: Equatable, Sendable {
    case leaf(PaneState)
    case split(axis: SplitAxis, ratio: Double, children: [EditorLayoutNode])

    fileprivate var panes: [PaneState] {
        switch self {
        case let .leaf(pane): return [pane]
        case let .split(_, _, children): return children.flatMap(\.panes)
        }
    }

    fileprivate func pane(id: PaneID) -> PaneState? {
        switch self {
        case let .leaf(pane): return pane.id == id ? pane : nil
        case let .split(_, _, children): return children[0].pane(id: id) ?? children[1].pane(id: id)
        }
    }

    fileprivate func replacingLeaf(
        _ id: PaneID, with transform: (PaneState) -> EditorLayoutNode
    ) -> EditorLayoutNode {
        switch self {
        case let .leaf(pane):
            return pane.id == id ? transform(pane) : self
        case let .split(axis, ratio, children):
            return .split(axis: axis, ratio: ratio, children: children.map { $0.replacingLeaf(id, with: transform) })
        }
    }

    fileprivate func removingLeaf(_ id: PaneID) -> (node: EditorLayoutNode?, nearest: PaneID?) {
        switch self {
        case let .leaf(pane):
            return (pane.id == id ? nil : self, nil)
        case let .split(axis, ratio, children):
            let firstChild = children[0].removingLeaf(id)
            guard let first = firstChild.node else { return (children[1], children[1].panes.first?.id) }
            if let nearest = firstChild.nearest {
                return (.split(axis: axis, ratio: ratio, children: [first, children[1]]), nearest)
            }
            let secondChild = children[1].removingLeaf(id)
            guard let second = secondChild.node else { return (first, first.panes.last?.id) }
            return (.split(axis: axis, ratio: ratio, children: [first, second]), secondChild.nearest)
        }
    }

    fileprivate mutating func resize(_ ratio: Double, at path: ArraySlice<Int>) {
        guard case let .split(axis, existingRatio, originalChildren) = self else { return }
        if let index = path.first {
            guard originalChildren.indices.contains(index) else { return }
            var children = originalChildren
            children[index].resize(ratio, at: path.dropFirst())
            self = .split(axis: axis, ratio: existingRatio, children: children)
        } else {
            self = .split(axis: axis, ratio: ratio, children: originalChildren)
        }
    }
}

package struct EditorPaneTree: Equatable, Sendable {
    package private(set) var root: EditorLayoutNode
    package private(set) var focusedPaneID: PaneID
    package private(set) var recentTabIDs: [EditorTabID] = []

    package init() {
        let pane = PaneState()
        root = .leaf(pane)
        focusedPaneID = pane.id
    }

    package init(root: EditorLayoutNode, focusedPaneID: PaneID, recentTabIDs: [EditorTabID] = []) {
        // A raw enum case can be built with an invalid child count. Normalize
        // the incoming value once so reducers only ever traverse binary splits.
        var paneIDs: Set<PaneID> = []
        var tabIDs: Set<EditorTabID> = []
        let normalized = Self.normalizing(root, paneIDs: &paneIDs, tabIDs: &tabIDs)
        self.root = normalized ?? .leaf(PaneState(id: focusedPaneID))
        self.focusedPaneID = self.root.pane(id: focusedPaneID)?.id ?? self.root.panes[0].id
        self.recentTabIDs = recentTabIDs
        reconcileRecentTabs()
    }

    package var allPanes: [PaneState] { root.panes }
    package var focusedPane: PaneState { root.pane(id: focusedPaneID) ?? root.panes[0] }
    package var focusedDocumentID: DocumentID? { focusedPane.activeTab?.documentID }
    package var referencedDocumentIDs: Set<DocumentID> {
        Set(allPanes.flatMap { $0.tabs.map(\.documentID) })
    }

    package func pane(id: PaneID) -> PaneState? {
        root.pane(id: id)
    }

    package func activeDocumentID(in paneID: PaneID) -> DocumentID? {
        pane(id: paneID)?.activeTab?.documentID
    }

    package func recentTabs(in paneID: PaneID? = nil) -> [(paneID: PaneID, tab: EditorTab)] {
        if let paneID {
            guard let pane = pane(id: paneID) else { return [] }
            let tabs = Dictionary(uniqueKeysWithValues: pane.tabs.map { ($0.id, $0) })
            let order = ([pane.activeTabID].compactMap { $0 }) + recentTabIDs.filter { $0 != pane.activeTabID }
            return order.compactMap { id in tabs[id].map { (paneID: paneID, tab: $0) } }
        }
        let tabs = Dictionary(uniqueKeysWithValues: allPanes.flatMap { pane in
            pane.tabs.map { ($0.id, (paneID: pane.id, tab: $0)) }
        })
        return recentTabIDs.compactMap { tabs[$0] }
    }

    package func referenceCount(for documentID: DocumentID) -> Int {
        allPanes.reduce(0) { count, pane in
            pane.tabs.contains(where: { $0.documentID == documentID }) ? count + 1 : count
        }
    }

    @discardableResult
    package mutating func openDocument(
        _ documentID: DocumentID, in paneID: PaneID?, inNewTab: Bool,
        replacingCleanUntitled: (DocumentID) -> Bool
    ) -> EditorTabID {
        var target = paneID.flatMap(pane(id:)) ?? focusedPane
        if let existing = target.tabs.first(where: { $0.documentID == documentID }) {
            target.activeTabID = existing.id
            replace(target)
            reconcileRecentTabs(visiting: existing.id)
            return existing.id
        }

        let newTab = EditorTab(documentID: documentID)
        if !inNewTab, let active = target.activeTab,
           replacingCleanUntitled(active.documentID), referenceCount(for: active.documentID) == 1,
           let index = target.tabs.firstIndex(of: active) {
            target.tabs[index] = newTab
        } else {
            target.tabs.append(newTab)
        }
        target.activeTabID = newTab.id
        replace(target)
        reconcileRecentTabs(visiting: newTab.id)
        return newTab.id
    }

    package mutating func selectTab(_ tabID: EditorTabID, in paneID: PaneID) {
        guard var pane = pane(id: paneID), pane.tabs.contains(where: { $0.id == tabID }) else { return }
        pane.activeTabID = tabID
        replace(pane)
        reconcileRecentTabs(visiting: tabID)
    }

    @discardableResult
    package mutating func splitFocused(axis: SplitAxis) -> PaneID? {
        let source = focusedPane
        guard let documentID = source.activeTab?.documentID else { return nil }
        let newPane = PaneState(tabs: [EditorTab(documentID: documentID)])
        root = root.replacingLeaf(source.id) { original in
            .split(axis: axis, ratio: 0.5, children: [.leaf(original), .leaf(newPane)])
        }
        focusPane(newPane.id)
        return newPane.id
    }

    package mutating func focusPane(_ id: PaneID) {
        guard pane(id: id) != nil else { return }
        focusedPaneID = id
        reconcileRecentTabs()
    }

    package mutating func focusNextPane() {
        advanceFocus(by: 1)
    }

    package mutating func focusPreviousPane() {
        advanceFocus(by: -1)
    }

    package mutating func closeTab(_ tabID: EditorTabID, in paneID: PaneID) {
        guard var pane = pane(id: paneID), pane.tabs.contains(where: { $0.id == tabID }) else { return }
        pane.removeTab(tabID)
        if pane.tabs.isEmpty, case .split = root {
            closePane(paneID)
        } else {
            replace(pane)
            reconcileRecentTabs()
        }
    }

    package mutating func closePane(_ paneID: PaneID) {
        guard case .split = root else { return }
        let removal = root.removingLeaf(paneID)
        guard let node = removal.node, let nearest = removal.nearest else { return }
        root = node
        if focusedPaneID == paneID { focusedPaneID = nearest }
        reconcileRecentTabs()
    }

    package mutating func mergeAllPanes() {
        var survivor = focusedPane
        var retained = Dictionary(uniqueKeysWithValues: survivor.tabs.map { ($0.documentID, $0.id) })
        var merged: [EditorTabID: EditorTabID] = [:]
        for pane in allPanes where pane.id != survivor.id {
            for tab in pane.tabs {
                if let twin = retained[tab.documentID] {
                    merged[tab.id] = twin
                } else {
                    retained[tab.documentID] = tab.id
                    survivor.tabs.append(tab)
                }
            }
        }
        root = .leaf(survivor)
        recentTabIDs = recentTabIDs.map { merged[$0] ?? $0 }
        reconcileRecentTabs()
    }

    // The insertion index names a slot in the displayed list, before removal.
    package mutating func moveTab(
        _ tabID: EditorTabID, from sourcePane: PaneID, to targetPane: PaneID,
        at targetIndex: Int?, copy: Bool
    ) {
        guard let source = pane(id: sourcePane),
              let sourceIndex = source.tabs.firstIndex(where: { $0.id == tabID }),
              var target = pane(id: targetPane) else { return }
        let tab = source.tabs[sourceIndex]
        let slot = max(0, min(targetIndex ?? target.tabs.count, target.tabs.count))
        if sourcePane == targetPane {
            if !copy {
                target.tabs.remove(at: sourceIndex)
                target.tabs.insert(tab, at: slot > sourceIndex ? slot - 1 : slot)
                replace(target)
            }
        } else {
            if let duplicate = target.tabs.first(where: { $0.documentID == tab.documentID }) {
                target.activeTabID = duplicate.id
            } else {
                let transferred = copy ? EditorTab(documentID: tab.documentID) : tab
                target.tabs.insert(transferred, at: slot)
                target.activeTabID = transferred.id
            }
            replace(target)
            focusedPaneID = targetPane
            if !copy { closeTab(tabID, in: sourcePane) }
        }
        focusPane(targetPane)
    }

    package mutating func dropTabOnEdge(
        _ tabID: EditorTabID, from sourcePane: PaneID, onto targetPane: PaneID, edge: DropEdge, copy: Bool
    ) {
        guard let source = pane(id: sourcePane),
              let tab = source.tabs.first(where: { $0.id == tabID }),
              pane(id: targetPane) != nil,
              copy || sourcePane != targetPane || source.tabs.count > 1 else { return }
        let transferred = copy ? EditorTab(documentID: tab.documentID) : tab
        let newPane = PaneState(tabs: [transferred])
        root = root.replacingLeaf(targetPane) { original in
            .split(axis: edge.axis, ratio: 0.5, children: edge.ordering(.leaf(original), .leaf(newPane)))
        }
        focusedPaneID = newPane.id
        if !copy { closeTab(tabID, in: sourcePane) }
        reconcileRecentTabs()
    }

    package mutating func setRatio(_ ratio: Double, forSplitAt path: [Int]) {
        guard !ratio.isNaN else { return }
        root.resize(Self.clampedRatio(ratio), at: path[...])
    }

    private mutating func replace(_ pane: PaneState) {
        root = root.replacingLeaf(pane.id) { _ in .leaf(pane) }
    }

    private mutating func advanceFocus(by step: Int) {
        let panes = allPanes
        guard let current = panes.firstIndex(where: { $0.id == focusedPaneID }) else { return }
        focusPane(panes[(current + step + panes.count) % panes.count].id)
    }

    private mutating func reconcileRecentTabs(visiting tabID: EditorTabID? = nil) {
        let panes = allPanes
        let live = panes.flatMap { $0.tabs.map(\.id) }
        var remaining = Set(live)
        // A background tab can activate without displacing the focused tab.
        // For old sessions, append unvisited tabs in stable pane order.
        let preferred = [focusedPane.activeTabID, tabID].compactMap { $0 }
        let fallbacks = panes.compactMap(\.activeTabID) + live
        recentTabIDs = (preferred + recentTabIDs + fallbacks).filter { remaining.remove($0) != nil }
    }

    private static func clampedRatio(_ ratio: Double) -> Double {
        ratio.isNaN ? 0.5 : min(max(ratio, 0.15), 0.85)
    }

    private static func normalizing(
        _ node: EditorLayoutNode, paneIDs: inout Set<PaneID>, tabIDs: inout Set<EditorTabID>
    ) -> EditorLayoutNode? {
        switch node {
        case var .leaf(pane):
            guard paneIDs.insert(pane.id).inserted else { return nil }
            var documents: Set<DocumentID> = []
            pane.tabs = pane.tabs.filter { tab in
                guard !documents.contains(tab.documentID), tabIDs.insert(tab.id).inserted else { return false }
                documents.insert(tab.documentID)
                return true
            }
            if pane.activeTab == nil { pane.activeTabID = pane.tabs.first?.id }
            return .leaf(pane)
        case let .split(axis, ratio, children):
            let binaryChildren = children.prefix(2).compactMap { normalizing($0, paneIDs: &paneIDs, tabIDs: &tabIDs) }
            guard binaryChildren.count == 2 else { return binaryChildren.first }
            return .split(axis: axis, ratio: clampedRatio(ratio), children: binaryChildren)
        }
    }
}
