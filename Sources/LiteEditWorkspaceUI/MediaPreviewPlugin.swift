import AppKit
import LiteEditCore
import LiteEditPluginAPI

package enum MediaZoom { case inwards, outwards, fit }

/// Lightweight file routing available before the preview plugin activates.
package struct PreviewFileRoute {
    package let editable: Bool
    package let isTable: Bool

    package init(editable: Bool, isTable: Bool) {
        self.editable = editable
        self.isTable = isTable
    }
}

@MainActor
package protocol MediaPreviewPlugin: EditorPlugin {
    var canZoom: Bool { get }
    var canSearch: Bool { get }
    var statusLabel: String? { get }
    var canToggleSVGSource: Bool { get }
    var canToggleTableSource: Bool { get }
    func focus()
    func formatJSON(minify: Bool) -> Task<Void, Never>?
    func focusSearch()
    func zoom(_ zoom: MediaZoom)
    func releaseTransientMemory()
    func toggleSVGSource(showSource: Bool)
    func toggleTableSource(showSource: Bool)
    func toggleMarkdownPreview() async throws
    func reconcile(focus: Bool)
    func refreshTableAssets(matching includes: (URL) -> Bool)
    func openSource(for tab: EditorTab) throws
    func copyState(from original: EditorTabID, to copy: EditorTabID)
    func restore(_ states: [EditorTabID: SessionMediaViewState])
    func snapshot() -> [EditorTabID: SessionMediaViewState]
}
