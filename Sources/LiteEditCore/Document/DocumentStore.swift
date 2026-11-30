import Foundation

@MainActor
package final class DocumentStore {
    private let events: EventBus
    private var indices: [DocumentID: Int] = [:]
    package private(set) var documents: [Document] = []
    package private(set) var activeDocumentID: DocumentID?

    package init(events: EventBus) {
        self.events = events
    }

    package var activeDocument: Document? {
        activeDocumentID.flatMap(document(id:))
    }

    package func document(id: DocumentID) -> Document? {
        indices[id].map { documents[$0] }
    }

    @discardableResult
    package func newDocument() -> Document {
        insert(Document())
    }

    @discardableResult
    package func openFile(url: URL, inNewTab: Bool) throws -> Document {
        if let existing = documents.first(where: { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }) {
            selectDocument(id: existing.id)
            return existing
        }

        let document = try Document.open(url: url)
        // Explorer can reuse a clean untitled tab. Modified buffers and other
        // files stay open even when the request came from an ordinary click.
        let reusable = inNewTab ? nil : activeDocument.flatMap {
            $0.fileURL == nil && !$0.isModified ? indices[$0.id] : nil
        }
        return insert(document, replacing: reusable)
    }

    package func selectDocument(id: DocumentID) {
        guard id != activeDocumentID, indices[id] != nil else { return }
        activeDocumentID = id
        events.emit(.activeDocumentChanged(id))
    }

    package func updateContent(id: DocumentID, content: String) {
        guard let index = indices[id], documents[index].updateContent(content) else { return }
        events.emit(.documentContentChanged(id: id, revision: documents[index].revision))
    }

    package func save(id: DocumentID) throws {
        guard let index = indices[id], let url = documents[index].fileURL else { return }
        try save(id: id, to: url)
    }

    package func save(id: DocumentID, to url: URL) throws {
        guard let index = indices[id] else { return }
        let previousLanguage = documents[index].language
        try documents[index].save(to: url)
        events.emit(.documentSaved(id: id, url: url, languageChanged: previousLanguage != documents[index].language))
    }

    // The caller resolves any save confirmation before requesting removal.
    package func closeDocument(id: DocumentID) {
        guard let index = indices.removeValue(forKey: id) else { return }
        documents.remove(at: index)
        for offset in index..<documents.count {
            indices[documents[offset].id] = offset
        }

        var changes: [EditorEvent] = [.documentClosed(id)]
        if activeDocumentID == id {
            activeDocumentID = documents.isEmpty ? nil : documents[min(index, documents.count - 1)].id
            changes.append(.activeDocumentChanged(activeDocumentID))
        }
        events.emit(changes)
    }

    private func insert(_ document: Document, replacing index: Int? = nil) -> Document {
        var changes: [EditorEvent] = []
        if let index {
            let previousID = documents[index].id
            indices[previousID] = nil
            changes.append(.documentClosed(previousID))
            documents[index] = document
            indices[document.id] = index
        } else {
            indices[document.id] = documents.count
            documents.append(document)
        }

        activeDocumentID = document.id
        changes.append(.documentOpened(document.id))
        changes.append(.activeDocumentChanged(document.id))
        events.emit(changes)
        return document
    }
}
