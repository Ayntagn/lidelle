import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

@MainActor
package final class MediaPreviewModule: EditorModule {
    package static let moduleID = "mediaPreview"
    package let id = moduleID
    private var rasterCache: MediaRasterCache?
    private var states: [EditorTabID: SessionMediaViewState] = [:]
    private struct Mount {
        weak var pane: EditorPaneViewController?
        let controller: MediaPreviewController
    }
    private var refresh: Task<Void, Never>?
    private var mounts: [PaneID: Mount] = [:]

    package func activate(context: ModuleContext) async throws {}

    package func deactivate() {
        refresh?.cancel()
        for id in Array(mounts.keys) { unmount(id) }
        states.removeAll()
    }

    package func reconcile(
        _ tree: EditorPaneTree, panes: [PaneID: EditorPaneViewController],
        asset: (DocumentID) -> MediaAsset?, loadSource: (DocumentID) -> Bool,
        dirtySource: (DocumentID) -> String?, onViewportChange: @escaping () -> Void,
        openSource: @escaping (PaneID, EditorTabID) -> Void
    ) {
        let visible = tree.allPanes.compactMap { state -> (EditorPaneViewController, EditorTab, MediaAsset)? in
            guard let pane = panes[state.id], !pane.showingDiff,
                  let tab = state.activeTab, let asset = asset(tab.documentID) else { return nil }
            return (pane, tab, asset)
        }
        let keep = Set(visible.compactMap { pane, tab, asset -> PaneID? in
            guard let mounted = mounts[pane.id], mounted.controller.tabID == tab.id,
                  mounted.controller.asset == asset, states[tab.id]?.source != true else { return nil }
            return pane.id
        })
        for pane in Array(mounts.keys) where !keep.contains(pane) { unmount(pane) }
        let live = Set(tree.allPanes.flatMap { $0.tabs.map(\.id) })
        states = states.filter { live.contains($0.key) }
        for (pane, tab, asset) in visible where !keep.contains(pane.id) {
            var state = states[tab.id] ?? .init()
            if state.source {
                if loadSource(tab.documentID) { continue }
                state.source = false
                states[tab.id] = state
            }
            let paneID = pane.id
            let cache = rasterCache ?? MediaRasterCache()
            rasterCache = cache
            let controller = MediaPreviewController(asset: asset, tabID: tab.id, state: state, cache: cache,
                                                    source: dirtySource(tab.documentID)) {
                openSource(paneID, tab.id)
            }
            controller.onViewportChange = onViewportChange
            mounts[paneID] = Mount(pane: pane, controller: controller)
            pane.setMediaPreview(controller)
        }
    }

    package func scheduleRefresh(for asset: MediaAsset, _ update: @escaping () -> Void) {
        for mount in mounts.values where mount.controller.asset == asset { mount.controller.cancelRendering() }
        refresh?.cancel()
        refresh = Task {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            update()
        }
    }

    package func setSource(_ source: Bool, tab: EditorTabID) {
        var state = mounts.values.first { $0.controller.tabID == tab }?.controller.state ?? states[tab] ?? .init()
        state.source = source
        states[tab] = state
    }

    package func copyState(from original: EditorTabID, to copy: EditorTabID) {
        states[copy] = snapshot()[original]
    }

    package func restore(_ states: [EditorTabID: SessionMediaViewState]) {
        for (id, state) in states { self.states[id] = state }
    }

    package func snapshot() -> [EditorTabID: SessionMediaViewState] {
        var result = states
        for mount in mounts.values {
            result[mount.controller.tabID] = mount.controller.state
        }
        return result
    }

    func clearRasterCache() { rasterCache?.clear() }

    private func unmount(_ id: PaneID) {
        guard let mount = mounts.removeValue(forKey: id) else { return }
        let tab = mount.controller.tabID
        var state = mount.controller.state
        state.source = states[tab]?.source ?? false
        states[tab] = state
        mount.controller.close()
        mount.pane?.setMediaPreview(nil)
        let asset = mount.controller.asset
        if asset.kind == .raster, !mounts.values.contains(where: { $0.controller.asset == asset }) {
            rasterCache?.discard(asset)
        }
    }
}
