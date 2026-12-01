import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI

extension CommandID {
    package static let openReviewWindow = CommandID("review.open")
    package static let peekDefinition = CommandID("review.peekDefinition")
    package static let promoteReviewWindow = CommandID("review.promote")
    package static let pinReviewWindow = CommandID("review.pin")
    package static let toggleReviewEditLock = CommandID("review.toggleEditLock")
    package static let applyReviewDiff = CommandID("review.applyDiff")
    package static let previousReviewResult = CommandID("review.previousResult")
    package static let nextReviewResult = CommandID("review.nextResult")
}

package struct ReviewLocation {
    package var documentID: DocumentID?
    package var url: URL?
    package var range: NavigationRange?
    package var revision: Int?
    package var viewport: EditorViewportState?
    package var subtitle: String?
    // The source line of the top visible fragment, used when offsets are stale.
    package var topPosition: NavigationPosition?

    package init(documentID: DocumentID? = nil, url: URL?, range: NavigationRange? = nil,
                 revision: Int? = nil, viewport: EditorViewportState? = nil, subtitle: String? = nil,
                 topPosition: NavigationPosition? = nil) {
        self.documentID = documentID
        self.url = url
        self.range = range
        self.revision = revision
        self.viewport = viewport
        self.subtitle = subtitle
        self.topPosition = topPosition
    }

    package init?(_ location: DocumentLocation, subtitle: String? = nil) {
        guard let url = FileDocumentURI.decode(location.uri) else { return nil }
        self.init(url: url, range: location.range, subtitle: subtitle)
    }
}

package struct ReviewDiffContent {
    package let sections: [DiffSection]
    package let jumpLocations: [String: ReviewLocation]
    package let apply: (@MainActor () async throws -> Void)?

    package init(sections: [DiffSection], jumpLocations: [String: ReviewLocation] = [:],
                 apply: (@MainActor () async throws -> Void)? = nil) {
        self.sections = sections
        self.jumpLocations = jumpLocations
        self.apply = apply
    }
}

@MainActor
package enum ReviewRequest {
    case source([ReviewLocation], selected: Int, anchor: NSRect? = nil)
    case diff(title: String, subtitle: String?, load: @MainActor () async throws -> ReviewDiffContent)
    case text(title: String, contents: String)
}

@MainActor
package protocol ReviewWindowPlugin: EditorPlugin {
    var hasOpenPanels: Bool { get }
    func show(_ request: ReviewRequest, from source: NSView?)
    func closeAll()
    func editor(in panel: NSWindow) -> EditorViewController?
    func hasMarkedText(for document: DocumentID) -> Bool
    func finishMarkedText()
    func handleKey(_ event: NSEvent, in panel: NSWindow) -> Bool
    func validate(_ command: CommandID, in panel: NSWindow) -> Bool?
    @discardableResult
    func run(_ command: CommandID, in panel: NSWindow) -> Bool
}

extension ReviewLocation {
    /// Capture just the selection and viewport coordinates. The document remains
    /// owned by the workspace or the current snapshot presentation.
    package mutating func capture(_ state: EditorViewportState, in document: Document, firstLine: Int = 1) {
        capture(state, in: document, map: TextCoordinateMap(lspText: document.content), firstLine: firstLine)
    }

    package mutating func capture(_ state: EditorViewportState, in document: Document,
                                  map: TextCoordinateMap, firstLine: Int = 1) {
        let saved = state.sessionState
        let selection = saved.selections.first ?? NSRange(location: 0, length: 0)
        func position(_ offset: Int) -> NavigationPosition {
            let point = map.position(atUTF16Offset: offset)
            return NavigationPosition(line: point.line + firstLine - 1, character: point.utf16Column)
        }
        range = NavigationRange(start: position(selection.location), end: position(NSMaxRange(selection)))
        topPosition = position(saved.scrollAnchor ?? 0)
        viewport = EditorViewportState(session: SessionEditorViewState(
            selections: [selection], affinityUpstream: saved.affinityUpstream,
            horizontalOffset: saved.horizontalOffset, verticalOffset: saved.verticalOffset,
            scrollAnchor: saved.scrollAnchor, lineFraction: saved.lineFraction, followsCaret: saved.followsCaret))
        if firstLine == 1, document.id == documentID { revision = document.revision }
    }

    package func resolvedViewport(in document: Document, firstLine: Int = 1) -> EditorViewportState {
        if let viewport, document.id == documentID, document.revision == revision { return viewport }
        let map = TextCoordinateMap(lspText: document.content)
        func offset(_ position: NavigationPosition) -> Int {
            map.utf16Offset(for: TextPosition(line: max(0, position.line) - (firstLine - 1), utf16Column: position.character))
        }
        let start = range.map { offset($0.start) } ?? 0
        let end = range.map { offset($0.end) } ?? start
        let saved = viewport?.sessionState
        return EditorViewportState(session: SessionEditorViewState(
            selections: [NSRange(location: start, length: max(0, end - start))],
            affinityUpstream: saved?.affinityUpstream ?? false, horizontalOffset: saved?.horizontalOffset ?? 0,
            verticalOffset: 0, scrollAnchor: topPosition.map(offset),
            lineFraction: saved?.lineFraction ?? 0, followsCaret: saved?.followsCaret ?? (topPosition == nil)))
    }
}
