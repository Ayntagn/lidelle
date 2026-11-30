import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class MarkdownPreviewModule: EditorModule {
    static let moduleID = ModuleID.markdownPreview.rawValue
    let id = MarkdownPreviewModule.moduleID

    private let present: (MarkdownPreviewViewController?) -> Void
    private var context: ModuleContext?
    private var subscription: EventBus.Token?
    private var controller: MarkdownPreviewViewController?
    private var renderTask: Task<Void, Never>?
    private var pending: Snapshot?
    private(set) var isPreviewRequested = false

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

    init(present: @escaping (MarkdownPreviewViewController?) -> Void) {
        self.present = present
    }

    static func supports(_ document: Document) -> Bool {
        document.language == .markdown
    }

    func activate(context: ModuleContext) async throws {
        self.context = context
        subscription = context.events.subscribe { [weak self] event in self?.handle(event) }
    }

    func deactivate() {
        hidePreview()
        if let subscription { context?.events.unsubscribe(subscription) }
        subscription = nil
        context = nil
    }

    func togglePreview() {
        if isPreviewRequested {
            hidePreview()
        } else if let document = context?.documents.activeDocument, Self.supports(document) {
            isPreviewRequested = true
            refresh(debounce: false)
        }
    }

    private func hidePreview() {
        isPreviewRequested = false
        removePanel()
    }

    private func removePanel() {
        renderTask?.cancel()
        renderTask = nil
        pending = nil
        guard controller != nil else { return }
        controller = nil
        present(nil)
    }

    private func handle(_ event: EditorEvent) {
        guard isPreviewRequested else { return }
        switch event {
        case .activeDocumentChanged:
            refresh(debounce: false)
        case let .documentSaved(id, _, _) where id == context?.documents.activeDocumentID:
            refresh(debounce: false)
        case let .documentLanguageChanged(id) where id == context?.documents.activeDocumentID:
            refresh(debounce: false)
        case let .documentContentChanged(id, _) where id == context?.documents.activeDocumentID:
            refresh(debounce: true)
        default:
            break
        }
    }

    private func refresh(debounce: Bool) {
        guard let document = context?.documents.activeDocument, Self.supports(document) else {
            removePanel()
            return
        }
        let snapshot = Snapshot(document)
        guard pending != snapshot else { return }
        let newDocument = pending?.id != document.id
        pending = snapshot

        let controller: MarkdownPreviewViewController
        if let existing = self.controller {
            controller = existing
        } else {
            controller = MarkdownPreviewViewController { [weak self] in self?.hidePreview() }
            self.controller = controller
            present(controller)
        }
        if newDocument { controller.display(NSAttributedString(), resetViewport: true) }

        renderTask?.cancel()
        renderTask = Task { [weak controller] in
            if debounce {
                do { try await Task.sleep(for: .milliseconds(150)) }
                catch { return }
            }
            let preview = await MarkdownPreviewRenderer.render(document)
            guard !Task.isCancelled else { return }
            controller?.display(preview, resetViewport: newDocument)
        }
    }
}
