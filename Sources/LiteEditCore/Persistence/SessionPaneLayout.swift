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

    fileprivate struct Restoration: Sendable {
        let tree: EditorPaneTree
        let documents: [Document]
        let offsets: CaretOffsets
        let viewStates: ViewStates
        let mediaStates: [EditorTabID: SessionMediaViewState]
    }

    package struct Prepared: Sendable {
        fileprivate let restoration: Restoration
        fileprivate let versioned: Bool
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
        let fileIndices = panes.flatMap { $0.tabs.map(\.fileIndex) }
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
        var restored: [Int: Document] = [:]
        var documents: [URL: Document] = [:]
        var seen: Set<Int> = []
        var attempted: Set<URL> = []
        for index in fileIndices where files.indices.contains(index) && seen.insert(index).inserted {
            guard files[index].hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: files[index]).standardizedFileURL
            if attempted.insert(url).inserted {
                documents[url] = Self.restoreFile(at: url, asset: asset)
            }
            restored[index] = documents[url]
        }
        return restored
    }

    fileprivate static func restoreFile(at url: URL, asset: (URL) -> Document?) -> Document? {
        guard let properties = try? url.resolvingSymlinksInPath().resourceValues(
            forKeys: [.isRegularFileKey, .isReadableKey]),
              properties.isRegularFile == true, properties.isReadable == true else { return nil }
        // The store materializes only the final active text tab in each pane.
        return asset(url) ?? Document(deferredFileURL: url)
    }

    var containsFileReference: Bool? {
        guard let panes = validatedPanes() else { return nil }
        return panes.contains { pane in
            pane.tabs.contains { tab in
                let index = tab.fileIndex
                return files.indices.contains(index) && files[index].hasPrefix("/")
            }
        }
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
        guard let prepared = Self.prepareSessionLayout(snapshot, defaultPaneID: paneTree.focusedPaneID,
                                                       asset: asset) else { return [:] }
        return restoreSessionLayout(prepared, viewStates: applyViewStates, mediaStates: applyMediaStates)
    }

    /// Resolve saved tabs and read the active files before installing the layout on the main actor.
    nonisolated package static func prepareSessionLayout(
        _ snapshot: SessionSnapshot, defaultPaneID: PaneID, asset: (URL) -> Document?
    ) -> SessionPaneLayout.Prepared? {
        let versioned = snapshot.layout?.restore(asset: asset)
        guard let restored = versioned ?? prepareLegacySession(snapshot, paneID: defaultPaneID, asset: asset) else {
            return nil
        }
        var tree = restored.tree
        let byID = Dictionary(uniqueKeysWithValues: restored.documents.map { ($0.id, $0) })
        let materialized = materializeActiveDocuments(in: &tree) { byID[$0] }
        let loaded = Dictionary(uniqueKeysWithValues: materialized.map { ($0.id, $0) })
        let references = tree.referencedDocumentIDs
        guard !references.isEmpty else { return nil }
        let survivors = restored.documents.compactMap { references.contains($0.id) ? loaded[$0.id] ?? $0 : nil }
        return .init(restoration: .init(tree: tree, documents: survivors, offsets: restored.offsets,
                                       viewStates: restored.viewStates, mediaStates: restored.mediaStates),
                     versioned: versioned != nil)
    }

    nonisolated private static func prepareLegacySession(
        _ snapshot: SessionSnapshot, paneID: PaneID, asset: (URL) -> Document?
    ) -> SessionPaneLayout.Restoration? {
        var seen: Set<URL> = []
        let restored = snapshot.files.compactMap { file -> Document? in
            guard seen.insert(file.standardizedFileURL).inserted else { return nil }
            return SessionPaneLayout.restoreFile(at: file, asset: asset)
        }
        guard !restored.isEmpty else { return nil }
        let activeFile = snapshot.restoredActiveFile(among: restored.compactMap(\.fileURL))
        let tabs = restored.map { EditorTab(documentID: $0.id) }
        let activeTab = zip(restored, tabs).first { $0.0.fileURL == activeFile }?.1
        let pane = PaneState(id: paneID, tabs: tabs, activeTabID: activeTab?.id)
        let tree = EditorPaneTree(root: .leaf(pane), focusedPaneID: pane.id)
        let offsets = restored.reduce(into: [DocumentID: Int]()) { offsets, document in
            guard let path = document.fileURL?.path, let offset = snapshot.cursors[path] else { return }
            offsets[document.id] = offset
        }
        return .init(tree: tree, documents: restored, offsets: [paneID: offsets], viewStates: [:], mediaStates: [:])
    }

    package func restoreSessionLayout(
        _ prepared: SessionPaneLayout.Prepared,
        viewStates applyViewStates: (([PaneID: [DocumentID: SessionEditorViewState]]) -> Void)? = nil,
        mediaStates applyMediaStates: (([EditorTabID: SessionMediaViewState]) -> Void)? = nil
    ) -> [PaneID: [DocumentID: Int]] {
        let restored = prepared.restoration
        guard installRestoredLayout(restored.tree, with: restored.documents) else { return [:] }
        var offsets: SessionPaneLayout.CaretOffsets = prepared.versioned ? [:] : [paneTree.focusedPaneID: [:]]
        var viewStates: SessionPaneLayout.ViewStates = [:]
        for pane in paneTree.allPanes {
            for tab in pane.tabs {
                guard let document = document(id: tab.documentID) else { continue }
                let offset = restored.offsets[pane.id]?[document.id]
                let state = restored.viewStates[pane.id]?[document.id]
                guard offset != nil || state != nil else { continue }
                let hasText = document.isContentLoaded && (!prepared.versioned || !document.isAssetPlaceholder)
                let text = hasText ? document.content as NSString : nil
                if let offset {
                    offsets[pane.id, default: [:]][document.id] = text.map {
                        TextCoordinateMap.clampToCharacterBoundary(offset, in: $0)
                    } ?? max(0, offset)
                }
                if let state {
                    viewStates[pane.id, default: [:]][document.id] = state.clamped(in: text)
                }
            }
        }
        if prepared.versioned {
            applyViewStates?(viewStates)
            applyMediaStates?(restored.mediaStates)
        }
        return offsets
    }
}
