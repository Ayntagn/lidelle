import Foundation

package struct SessionEditorViewState: Codable, Equatable, Sendable {
    package let selections: [NSRange]
    package let affinityUpstream: Bool
    package let horizontalOffset: Double
    package let verticalOffset: Double
    package let scrollAnchor: Int?
    package let lineFraction: Double
    package let followsCaret: Bool

    package init(selections: [NSRange], affinityUpstream: Bool, horizontalOffset: Double,
                 verticalOffset: Double, scrollAnchor: Int?, lineFraction: Double, followsCaret: Bool) {
        self.selections = selections
        self.affinityUpstream = affinityUpstream
        self.horizontalOffset = horizontalOffset
        self.verticalOffset = verticalOffset
        self.scrollAnchor = scrollAnchor
        self.lineFraction = lineFraction
        self.followsCaret = followsCaret
    }

    fileprivate func clamped(in text: NSString?) -> SessionEditorViewState {
        let length = text?.length ?? Int.max
        func boundary(_ offset: Int) -> Int {
            if let text { return TextCoordinateMap.clampToCharacterBoundary(offset, in: text) }
            return max(0, offset)
        }
        let ranges = selections.compactMap { range -> NSRange? in
            guard range.location != NSNotFound else { return nil }
            let position = min(max(range.location, 0), length)
            let start = boundary(position)
            let end = boundary(position + min(max(range.length, 0), length - position))
            return NSRange(location: start, length: end - start)
        }
        return SessionEditorViewState(
            selections: ranges.isEmpty ? [NSRange(location: 0, length: 0)] : ranges,
            affinityUpstream: affinityUpstream,
            horizontalOffset: horizontalOffset.isFinite ? max(0, horizontalOffset) : 0,
            verticalOffset: verticalOffset.isFinite ? max(0, verticalOffset) : 0,
            scrollAnchor: scrollAnchor.map(boundary),
            lineFraction: lineFraction.isFinite ? min(max(0, lineFraction), 1) : 0,
            followsCaret: followsCaret)
    }
}

package struct SessionMediaViewState: Codable, Equatable, Sendable {
    package let zoom: Double
    package let x: Double
    package let y: Double
    package let page: Int
    package let fit: Bool
    package var source: Bool

    package init(zoom: Double = 1, x: Double = 0, y: Double = 0, page: Int = 0,
                 fit: Bool = true, source: Bool = false) {
        self.zoom = zoom
        self.x = x
        self.y = y
        self.page = page
        self.fit = fit
        self.source = source
    }

    fileprivate var clamped: Self {
        .init(zoom: zoom.isFinite ? min(24, max(0.001, zoom)) : 1,
              x: x.isFinite ? max(0, x) : 0, y: y.isFinite ? max(0, y) : 0,
              page: max(0, page), fit: fit, source: source)
    }
}

package struct SessionPaneLayout: Codable, Sendable {
    private static let eagerFileLimit = 15
    private static let eagerByteLimit = 8 * 1024 * 1024

    private struct Tab: Codable, Sendable {
        let id: EditorTabID
        let fileIndex: Int
        let caretOffset: Int?
        let viewState: SessionEditorViewState?
        let mediaState: SessionMediaViewState?
    }

    private struct Pane: Codable, Sendable {
        let id: PaneID
        let tabs: [Tab]
        let activeTabID: EditorTabID?
    }

    private enum Node: Codable, Sendable {
        case leaf(Pane)
        case split(axis: SplitAxis, ratio: Double, children: [Int])
    }

    fileprivate typealias CaretOffsets = [PaneID: [DocumentID: Int]]
    fileprivate typealias ViewStates = [PaneID: [DocumentID: SessionEditorViewState]]

    fileprivate struct Restoration {
        let tree: EditorPaneTree
        let documents: [Document]
        let offsets: CaretOffsets
        let viewStates: ViewStates
        let mediaStates: [EditorTabID: SessionMediaViewState]
    }

    private let files: [String]
    // Children precede their parent. Flat storage keeps Codable independent
    // of tree depth and gives validation a simple check against cycles.
    private let nodes: [Node]
    private let focusedPaneID: PaneID
    private let recentTabIDs: [EditorTabID]?

    fileprivate init(
        tree: EditorPaneTree, documents: [Document], caretOffsets: CaretOffsets, viewStates: ViewStates,
        mediaStates: [EditorTabID: SessionMediaViewState]
    ) {
        var fileIndices: [URL: Int] = [:]
        var files: [String] = []
        var nodes: [Node] = []
        let urls = Dictionary(uniqueKeysWithValues: documents.compactMap { document in
            document.fileURL.map { (document.id, $0.standardizedFileURL) }
        })

        func encode(_ node: EditorLayoutNode) -> Int {
            switch node {
            case let .leaf(pane):
                let tabs = pane.tabs.compactMap { tab -> Tab? in
                    guard let url = urls[tab.documentID] else { return nil }
                    let fileIndex = fileIndices[url] ?? files.count
                    if fileIndex == files.count {
                        fileIndices[url] = fileIndex
                        files.append(url.path)
                    }
                    return Tab(id: tab.id, fileIndex: fileIndex, caretOffset: caretOffsets[pane.id]?[tab.documentID],
                               viewState: viewStates[pane.id]?[tab.documentID], mediaState: mediaStates[tab.id])
                }
                nodes.append(.leaf(Pane(id: pane.id, tabs: tabs, activeTabID: pane.activeTabID)))
            case let .split(axis, ratio, children):
                let childIndices = children.map(encode)
                nodes.append(.split(axis: axis, ratio: ratio, children: childIndices))
            }
            return nodes.count - 1
        }

        _ = encode(tree.root)
        self.files = files
        self.nodes = nodes
        self.focusedPaneID = tree.focusedPaneID
        self.recentTabIDs = tree.recentTabIDs
    }

    fileprivate func restore(asset: (URL) -> Document?) -> Restoration? {
        guard let panes = validatedPanes() else { return nil }
        let rootIndex = nodes.count - 1
        let activeFileIndices = panes.compactMap { pane in pane.tabs.first { $0.id == pane.activeTabID }?.fileIndex }
        let fileIndices = activeFileIndices + panes.flatMap { $0.tabs.map(\.fileIndex) }
        let byIndex = restoreFiles(from: fileIndices, asset: asset)

        var offsets: CaretOffsets = [:]
        var viewStates: ViewStates = [:]
        var mediaStates: [EditorTabID: SessionMediaViewState] = [:]
        func restoreNode(_ index: Int) -> EditorLayoutNode? {
            switch nodes[index] {
            case let .leaf(saved):
                var seen: Set<DocumentID> = []
                let restored = saved.tabs.enumerated().compactMap { index, tab -> (Int, EditorTab)? in
                    guard let document = byIndex[tab.fileIndex], seen.insert(document.id).inserted else { return nil }
                    if let offset = tab.caretOffset {
                        offsets[saved.id, default: [:]][document.id] = offset
                    }
                    if let state = tab.viewState {
                        viewStates[saved.id, default: [:]][document.id] = state
                    }
                    if let state = tab.mediaState { mediaStates[tab.id] = state.clamped }
                    return (index, EditorTab(id: tab.id, documentID: document.id))
                }
                guard let first = restored.first else { return nil }
                let preferredIndex = saved.tabs.firstIndex { $0.id == saved.activeTabID } ?? first.0
                let activeTab = (restored.first { $0.0 >= preferredIndex } ?? restored[restored.count - 1]).1
                return .leaf(PaneState(id: saved.id, tabs: restored.map(\.1), activeTabID: activeTab.id))
            case let .split(axis, ratio, children):
                let surviving = children.compactMap(restoreNode)
                guard surviving.count == 2 else { return surviving.first }
                return .split(axis: axis, ratio: ratio, children: surviving)
            }
        }

        let root = restoreNode(rootIndex) ?? .leaf(PaneState(id: focusedPaneID))
        var tree = EditorPaneTree(root: root, focusedPaneID: focusedPaneID, recentTabIDs: recentTabIDs ?? [])
        if tree.pane(id: focusedPaneID) == nil, let originalFocus = panes.firstIndex(where: { $0.id == focusedPaneID }) {
            let candidates = panes[originalFocus...].map(\.id) + panes[..<originalFocus].reversed().map(\.id)
            if let nearest = candidates.first(where: { tree.pane(id: $0) != nil }) {
                tree.focusPane(nearest)
            }
        }

        let references = tree.referencedDocumentIDs
        var included: Set<DocumentID> = []
        let documents = files.indices.compactMap { index -> Document? in
            guard let document = byIndex[index], references.contains(document.id),
                  included.insert(document.id).inserted else { return nil }
            return document
        }
        return Restoration(tree: tree, documents: documents, offsets: offsets, viewStates: viewStates, mediaStates: mediaStates)
    }

    private func restoreFiles(from fileIndices: [Int], asset: (URL) -> Document?) -> [Int: Document] {
        var urls: [Int: URL] = [:]
        var attempted: Set<URL> = []
        var eligible: [URL] = []
        var remainingBudget = Self.eagerByteLimit
        for index in fileIndices where files.indices.contains(index) && urls[index] == nil {
            guard files[index].hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: files[index]).standardizedFileURL
            urls[index] = url
            guard attempted.insert(url).inserted,
                  let properties = try? url.resolvingSymlinksInPath().resourceValues(
                    forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey]),
                  properties.isRegularFile == true, properties.isReadable == true else { continue }
            eligible.append(url)
            if remainingBudget >= 0 {
                remainingBudget -= min(properties.fileSize ?? 0, remainingBudget + 1)
            }
        }
        let deferInactive = eligible.count > Self.eagerFileLimit || remainingBudget < 0
        var opened: [URL: Document] = [:]
        for url in eligible {
            opened[url] = asset(url) ?? (deferInactive ? Document(deferredFileURL: url) : try? Document.open(url: url))
        }
        return urls.compactMapValues { opened[$0] }
    }

    private func validatedPanes() -> [Pane]? {
        var panes: [Pane] = []
        var paneIDs: Set<PaneID> = []
        var tabIDs: Set<EditorTabID> = []
        var visited: Set<Int> = []
        func visit(_ index: Int, depth: Int) -> Bool {
            guard depth <= 64, nodes.indices.contains(index), visited.insert(index).inserted else { return false }
            switch nodes[index] {
            case let .leaf(pane):
                guard paneIDs.insert(pane.id).inserted,
                      pane.tabs.allSatisfy({ tabIDs.insert($0.id).inserted }) else { return false }
                panes.append(pane)
                return true
            case let .split(_, _, children):
                guard children.count == 2 else { return false }
                return children.allSatisfy { $0 < index && visit($0, depth: depth + 1) }
            }
        }
        guard visit(nodes.count - 1, depth: 0), visited.count == nodes.count else { return nil }
        return panes
    }
}

extension DocumentStore {
    package func makeSessionLayout(
        caretOffsets: [PaneID: [DocumentID: Int]],
        viewStates: [PaneID: [DocumentID: SessionEditorViewState]] = [:],
        mediaStates: [EditorTabID: SessionMediaViewState] = [:]
    ) -> SessionPaneLayout {
        SessionPaneLayout(tree: paneTree, documents: documents, caretOffsets: caretOffsets, viewStates: viewStates, mediaStates: mediaStates)
    }

    /// Restores readable files in one workspace transaction and returns carets
    /// keyed by the saved pane IDs and the freshly assigned document IDs.
    @discardableResult
    package func restoreSessionLayout(
        _ snapshot: SessionSnapshot,
        viewStates applyViewStates: (([PaneID: [DocumentID: SessionEditorViewState]]) -> Void)? = nil,
        asset: (URL) -> Document? = { _ in nil },
        mediaStates applyMediaStates: (([EditorTabID: SessionMediaViewState]) -> Void)? = nil
    ) -> [PaneID: [DocumentID: Int]] {
        if let restored = snapshot.layout?.restore(asset: asset) {
            guard installRestoredLayout(restored.tree, with: restored.documents) else { return [:] }
            var offsets: SessionPaneLayout.CaretOffsets = [:]
            var viewStates: SessionPaneLayout.ViewStates = [:]
            for pane in paneTree.allPanes {
                for tab in pane.tabs {
                    guard let document = document(id: tab.documentID) else { continue }
                    let text = document.isContentLoaded && !document.isAssetPlaceholder ? document.content as NSString : nil
                    if let offset = restored.offsets[pane.id]?[document.id] {
                        offsets[pane.id, default: [:]][document.id] = text.map {
                            TextCoordinateMap.clampToCharacterBoundary(offset, in: $0)
                        } ?? max(0, offset)
                    }
                    if let state = restored.viewStates[pane.id]?[document.id] {
                        viewStates[pane.id, default: [:]][document.id] = state.clamped(in: text)
                    }
                }
            }
            applyViewStates?(viewStates)
            applyMediaStates?(restored.mediaStates)
            return offsets
        }

        var seen: Set<URL> = []
        let restored = snapshot.files.compactMap { file -> Document? in
            guard seen.insert(file.standardizedFileURL).inserted else { return nil }
            return asset(file) ?? (try? Document.open(url: file))
        }
        guard !restored.isEmpty else { return [:] }
        let activeFile = snapshot.restoredActiveFile(among: restored.compactMap(\.fileURL))
        let tabs = restored.map { EditorTab(documentID: $0.id) }
        let activeTab = zip(restored, tabs).first { $0.0.fileURL == activeFile }?.1
        let pane = PaneState(id: paneTree.focusedPaneID, tabs: tabs, activeTabID: activeTab?.id)
        let tree = EditorPaneTree(root: .leaf(pane), focusedPaneID: pane.id)
        let offsets = restored.reduce(into: [DocumentID: Int]()) { offsets, document in
            guard let path = document.fileURL?.path, let offset = snapshot.cursors[path] else { return }
            offsets[document.id] = TextCoordinateMap.clampToCharacterBoundary(offset, in: document.content as NSString)
        }
        guard installRestoredLayout(tree, with: restored) else { return [:] }
        return [pane.id: offsets]
    }
}
