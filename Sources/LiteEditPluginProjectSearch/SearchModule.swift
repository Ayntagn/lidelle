import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
package final class SearchModule: EditorPlugin {
    private static let panel = SidebarPanel.search
    package let id = ModuleID.search.rawValue
    private weak var window: (any WorkspacePluginHost)?
    private var controller: ProjectSearchViewController?
    private var navigation: Task<Void, Never>?

    private init(window: (any WorkspacePluginHost)?) { self.window = window }

    package static func descriptor(for window: any WorkspacePluginHost) -> PluginDescriptor {
        PluginDescriptor(id: ModuleID.search.rawValue, title: "Project Search",
                         summary: "Find and replace text across workspace files.",
                         keywords: ["find", "replace"], triggers: [.sidebar(panel.id)]) { [weak window] in
            SearchModule(window: window)
        }
    }

    package func activate(in host: any PluginHost) async throws {
        guard window != nil else { throw CancellationError() }
        let controller = ProjectSearchViewController(documents: host.documents,
            applyBuffers: { [weak window, weak host] groups in
                let revisions = groups.map { PluginDocumentRevision(documentID: $0.documentID, revision: $0.revision) }
                return host?.withCurrentRevisions(revisions) {
                    window?.activeEditor.applyTextEditGroups(groups, actionName: L10n.text("Replace All")) ?? false
                } ?? false
            }, openMatch: { [weak self] url, line, range in
                self?.openMatch(url, line: line, range: range)
            })
        self.controller = controller
        controller.setRoot(host.workspace.rootURL)
        host.registerView(in: .sidebar(Self.panel.id)) { controller }
        host.subscribe { [weak self, weak controller] event in
            switch event {
            case let .workspaceOpened(url):
                self?.navigation?.cancel()
                controller?.setRoot(url)
            case .documentSaved, .repositoryCheckout, .repositoryWorktreeChanged: controller?.refreshSearch()
            default: break
            }
        }
    }

    package func deactivate() async {
        navigation?.cancel()
        controller?.cancelSearch()
        controller = nil
    }

    private func openMatch(_ url: URL, line: WorkspaceSearchLineMatch, range: NSRange) {
        guard let window, !window.isClosing else { return }
        navigation?.cancel()
        let origin = window.displayedLocation
        do {
            let document = try window.openFileInPane(url, inNewTab: true)
            if document.isAssetPlaceholder { try window.openEditableSource(at: url, document: document) }
            if window.activeEditor.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview) {
                window.recordJump(from: origin)
                return
            }
            let paneID = window.editorLayout.focusedPaneID
            navigation = Task { [weak window] in
                guard let window else { return }
                await window.documents.refreshFileFromDisk(id: document.id)
                guard !Task.isCancelled, !window.isClosing, window.editorLayout.focusedPaneID == paneID,
                      window.documents.activeDocumentID == document.id, !window.showingDiff else { return }
                if window.activeEditor.selectMatch(atLine: line.lineNumber, range: range, preview: line.preview) {
                    window.recordJump(from: origin)
                    return
                }
                guard let parent = window.window else { return }
                let alert = NSAlert()
                alert.messageText = L10n.text("The match has changed in the editor.")
                alert.informativeText = L10n.text("Project Search reads files from disk. Run the search again after saving or discarding any edits.")
                alert.beginSheetModal(for: parent, completionHandler: nil)
            }
        } catch {
            if let parent = window.window { LocalizedIssue.alert(error).beginSheetModal(for: parent, completionHandler: nil) }
        }
    }
}
