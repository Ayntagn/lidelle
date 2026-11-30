import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
package final class MarkdownPreviewModule: EditorModule {
    package static let moduleID = ModuleID.markdownPreview.rawValue
    package let id = MarkdownPreviewModule.moduleID

    private let present: (PaneID, MarkdownPreviewViewController?) -> Void
    private let themeManager: ThemeManager?
    private var context: ModuleContext?
    private var subscription: EventBus.Token?
    private var previews: [PaneID: Preview] = [:]

    private final class Preview {
        var controller: MarkdownPreviewViewController?
        var renderTask: Task<Void, Never>?
        var pending: Snapshot?
    }

    private struct Snapshot: Equatable {
        let id: DocumentID
        let revision: Int
        let fileURL: URL?

        init(_ document: Document) {
            id = document.id
            revision = document.revision
            fileURL = document.fileURL
        }
    }

    package init(themeManager: ThemeManager? = nil, present: @escaping (PaneID, MarkdownPreviewViewController?) -> Void) {
        self.themeManager = themeManager
        self.present = present
    }

    package static func supports(_ document: Document) -> Bool {
        document.language == .markdown
    }

    package func activate(context: ModuleContext) async throws {
        self.context = context
        subscription = context.events.subscribe { [weak self] event in self?.handle(event) }
    }

    package func deactivate() {
        for id in Array(previews.keys) { hidePreview(in: id) }
        if let subscription { context?.events.unsubscribe(subscription) }
        subscription = nil
        context = nil
    }

    package func togglePreview(in id: PaneID) {
        if previews[id] != nil {
            hidePreview(in: id)
        } else if let document = document(in: id), Self.supports(document) {
            let preview = Preview()
            previews[id] = preview
            refresh(preview, in: id, debounce: false)
        }
    }

    private func document(in id: PaneID) -> Document? {
        guard let documents = context?.documents else { return nil }
        return documents.paneTree.activeDocumentID(in: id).flatMap(documents.document(id:))
    }

    private func hidePreview(in id: PaneID) {
        guard let preview = previews.removeValue(forKey: id) else { return }
        removePanel(preview, in: id)
    }

    private func removePanel(_ preview: Preview, in id: PaneID) {
        preview.renderTask?.cancel()
        preview.renderTask = nil
        preview.pending = nil
        guard preview.controller != nil else { return }
        preview.controller = nil
        present(id, nil)
    }

    private func handle(_ event: EditorEvent) {
        guard let layout = context?.documents.paneTree, !previews.isEmpty else { return }
        switch event {
        case .paneLayoutChanged:
            for (id, preview) in Array(previews) {
                if layout.pane(id: id) != nil { refresh(preview, in: id, debounce: false) }
                else { hidePreview(in: id) }
            }
        case let .documentSaved(id, _, _), let .documentLanguageChanged(id), let .documentFileURLChanged(id):
            for (pane, preview) in previews where layout.activeDocumentID(in: pane) == id {
                refresh(preview, in: pane, debounce: false)
            }
        case let .documentContentChanged(id, _):
            for (pane, preview) in previews where layout.activeDocumentID(in: pane) == id {
                refresh(preview, in: pane, debounce: true)
            }
        default:
            break
        }
    }

    private func refresh(_ preview: Preview, in pane: PaneID, debounce: Bool) {
        guard let document = document(in: pane), Self.supports(document) else {
            removePanel(preview, in: pane)
            return
        }
        let snapshot = Snapshot(document)
        guard preview.pending != snapshot else { return }
        let newDocument = preview.pending?.id != document.id
        preview.pending = snapshot

        let controller: MarkdownPreviewViewController
        if let existing = preview.controller {
            controller = existing
        } else {
            controller = MarkdownPreviewViewController(themeManager: themeManager) { [weak self] in self?.hidePreview(in: pane) }
            preview.controller = controller
            present(pane, controller)
        }
        if newDocument { controller.display(AttributedString(), resetViewport: true) }

        preview.renderTask?.cancel()
        preview.renderTask = Task { [weak controller] in
            if debounce {
                do { try await Task.sleep(for: .milliseconds(150)) }
                catch { return }
            }
            let markdown = await MarkdownPreviewRenderer.parse(document)
            guard !Task.isCancelled else { return }
            controller?.display(markdown, resetViewport: newDocument)
        }
    }
}
