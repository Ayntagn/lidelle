import AppKit
import LiteEditCore
import LiteEditPluginAPI

@MainActor
package protocol ShellPlugin: EditorPlugin {
    var hasActiveWaitStreams: Bool { get }
    func accept(_ url: URL)
    func install()
    func reconcile(_ tree: EditorPaneTree)
    func transfer(from original: EditorTabID, to survivor: EditorTabID)
}

@MainActor
package protocol ExplorerPlugin: EditorPlugin {
    var isWatchingWorkspace: Bool { get }
    func revealFile(_ url: URL)
    func handleShortcut(_ event: NSEvent) -> Bool
    func applyOperation(_ operation: WorkspaceFileOperation) throws -> URL
    func updateWorkspace(_ root: URL)
    func refresh(_ changes: WorkspacePathChanges)
}

@MainActor
package protocol PluginSidebarFocus: AnyObject {
    func focusSidebar()
}
