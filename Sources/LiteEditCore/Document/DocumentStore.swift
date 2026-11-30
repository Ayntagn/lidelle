import Foundation

@MainActor
package final class DocumentStore {
    private let events: EventBus
    private var indices: [DocumentID: Int] = [:]
    private var diskChanges: [UUID: URL] = [:]
    private var diskReads: [DocumentID: UUID] = [:]
    /// Text input methods can temporarily hold edits outside the document model.
    package var hasUncommittedInput: ((DocumentID) -> Bool)?
    package private(set) var documents: [Document] = []
    package private(set) var paneTree = EditorPaneTree()

    package init(events: EventBus) {
        self.events = events
    }

    package var activeDocument: Document? {
        activeDocumentID.flatMap(document(id:))
    }

    package var activeDocumentID: DocumentID? { paneTree.focusedDocumentID }

    package func document(id: DocumentID) -> Document? {
        indices[id].map { documents[$0] }
    }

    @discardableResult
    package func newDocument(in paneID: PaneID? = nil, streaming: Bool = false) -> Document {
        open(Document(streaming: streaming), in: paneID, inNewTab: true)
    }

    @discardableResult
    package func openFile(url: URL, inNewTab: Bool, in paneID: PaneID? = nil, asAsset: Bool = false) throws -> Document {
        if var existing = openDocument(at: url) {
            let deferred = !existing.isContentLoaded
            try existing.loadContent()
            return open(existing, in: paneID, inNewTab: inNewTab, materialized: deferred)
        }
        let document = try asAsset ? Document(assetURL: url) : Document.open(url: url)
        return open(document, in: paneID, inNewTab: inNewTab)
    }

    package func openAssetSource(id: DocumentID) throws {
        guard let index = indices[id], documents[index].isAssetPlaceholder else { return }
        let previousLanguage = documents[index].language
        let previousSource = documents[index].languageSource
        try documents[index].openAssetSource()
        var changes: [EditorEvent] = [.documentContentChanged(id: id, revision: documents[index].revision)]
        if previousLanguage != documents[index].language || previousSource != documents[index].languageSource {
            changes.append(.documentLanguageChanged(id))
        }
        events.emit(changes)
    }

    package func finishStreaming(id: DocumentID, truncated: Bool) {
        guard let index = indices[id], documents[index].isStreaming else { return }
        let languageChanged = documents[index].finishStreaming(truncated: truncated)
        var changes: [EditorEvent] = [.documentEditabilityChanged(id)]
        if languageChanged { changes.append(.documentLanguageChanged(id)) }
        events.emit(changes)
    }

    /// Load a restored background tab for a consumer that needs its text
    /// without changing the active tab or the document's revision.
    package func loadDocumentContent(id: DocumentID) throws -> Document? {
        guard var document = document(id: id) else { return nil }
        guard !document.isContentLoaded else { return document }
        try document.loadContent()
        install(paneTree, materialized: [document])
        return document
    }

    /// Install all requested restored buffers only after every read succeeds.
    package func loadDocumentContents(ids: [DocumentID]) throws {
        var materialized: [Document] = []
        for id in ids {
            guard var document = document(id: id) else { throw CocoaError(.fileNoSuchFile) }
            guard !document.isContentLoaded else { continue }
            try document.loadContent()
            materialized.append(document)
        }
        if !materialized.isEmpty { install(paneTree, materialized: materialized) }
    }

    package func withDeferredEvents<T>(_ operation: () throws -> T) rethrows -> T {
        try events.withDeferredDelivery(operation)
    }

    package func selectDocument(id: DocumentID, in paneID: PaneID? = nil) {
        let target = paneID ?? paneTree.focusedPaneID
        guard let tab = paneTree.pane(id: target)?.tabs.first(where: { $0.documentID == id }) else { return }
        updatePaneTree { $0.selectTab(tab.id, in: target) }
    }

    package func updatePaneTree(_ operation: (inout EditorPaneTree) -> Void) {
        var updated = paneTree
        operation(&updated)
        guard updated != paneTree, updated.referencedDocumentIDs.allSatisfy({ indices[$0] != nil }) else { return }
        let materialized = Self.materializeActiveDocuments(in: &updated, lookup: document(id:))
        install(updated, materialized: materialized)
    }

    package func updateContent(id: DocumentID, content: String) {
        guard let revision = document(id: id)?.revision else { return }
        updateContent(id: id, content: content, baseRevision: revision)
    }

    /// A matching revision also accepts a byte-identical edit without emitting a change.
    @discardableResult
    package func updateContent(id: DocumentID, content: String, baseRevision: Int) -> Bool {
        guard let index = indices[id], documents[index].revision == baseRevision,
              documents[index].isContentLoaded, !documents[index].isStreaming,
              !documents[index].isAssetPlaceholder else { return false }
        replaceContent(at: index, with: content)
        return true
    }

    package func updateStreamingContent(id: DocumentID, content: String) {
        guard let index = indices[id], documents[index].isStreaming, documents[index].updateContent(content) else { return }
        var changes: [EditorEvent] = [.documentContentChanged(id: id, revision: documents[index].revision)]
        if documents[index].detectStreamingLanguage() { changes.append(.documentLanguageChanged(id)) }
        events.emit(changes)
    }

    private func replaceContent(at index: Int, with content: String) {
        if documents[index].updateContent(content) {
            events.emit(.documentContentChanged(id: documents[index].id, revision: documents[index].revision))
        }
    }

    package func setLanguage(_ language: DocumentLanguage?, for id: DocumentID) {
        guard let index = indices[id], documents[index].setLanguage(language) else { return }
        events.emit(.documentLanguageChanged(id))
    }

    package func save(id: DocumentID) throws {
        guard let index = indices[id], let url = documents[index].fileURL else { return }
        try save(id: id, to: url)
    }

    package func save(id: DocumentID, to url: URL) throws {
        try validateDiskWrite(to: url)
        reconcileBeforeSave(id: id, to: url)
        guard let index = indices[id] else { return }
        if let existing = openDocument(at: url), existing.id != id {
            throw FileAlreadyOpen(fileName: existing.displayName)
        }
        var updated = documents[index]
        let previousLanguage = updated.language
        let previousSource = updated.languageSource
        let previousRevision = updated.revision
        let previousDiskState = updated.diskState
        let deferred = !updated.isContentLoaded
        try updated.save(to: url)
        documents[index] = updated
        diskReads[id] = nil
        var changes: [EditorEvent] = deferred ? [.documentOpened(id)] : []
        if previousRevision != updated.revision {
            changes.append(.documentContentChanged(id: id, revision: updated.revision))
        }
        if previousDiskState != updated.diskState { changes.append(.documentDiskStateChanged(id)) }
        changes.append(.documentSaved(id: id, url: url, languageChanged: previousLanguage != updated.language || previousSource != updated.languageSource))
        events.emit(changes)
    }

    private func reconcileBeforeSave(id: DocumentID, to destination: URL) {
        guard let index = indices[id], let source = documents[index].fileURL,
              source.standardizedFileURL.path == destination.standardizedFileURL.path,
              documents[index].isContentLoaded, !documents[index].isAssetPlaceholder else { return }
        // A write can arrive before the FSEvents debounce has elapsed.
        diskReads[id] = nil
        reconcileDisk(at: index, with: DocumentDiskSnapshot(url: source, asAsset: false))
    }

    package func validateDiskWrite(to url: URL) throws {
        if diskChanges.values.contains(where: { Self.contains(url, in: $0) }) {
            throw WorkspaceDiskChangeInProgress()
        }
    }

    package func performDiskChange(in directory: URL, operation: () async throws -> Void) async rethrows {
        let id = UUID()
        diskChanges[id] = directory
        defer { diskChanges[id] = nil }
        do {
            try await operation()
        } catch {
            await refreshFilesFromDisk(in: directory)
            throw error
        }
        await refreshFilesFromDisk(in: directory)
    }

    private func refreshFilesFromDisk(in directory: URL) async {
        let openFiles = documents.compactMap { document -> DocumentID? in
            guard let url = document.fileURL, Self.contains(url, in: directory) else { return nil }
            return document.id
        }
        for id in openFiles {
            guard !Task.isCancelled else { return }
            await refreshFileFromDisk(id: id)
        }
    }

    package func refreshFilesFromDisk(matching changes: WorkspacePathChanges) async {
        let ids = documents.compactMap { document -> DocumentID? in
            guard let url = document.fileURL,
                  !diskChanges.values.contains(where: { Self.contains(url, in: $0) }),
                  WorkspacePathChanges.accepts(url, in: changes.root),
                  changes.requiresRescan || changes.documents.contains(where: { Self.contains(url, in: $0) })
            else { return nil }
            return document.id
        }
        for id in ids {
            guard !Task.isCancelled else { return }
            await refreshFileFromDisk(id: id)
        }
    }

    package func refreshFileFromDisk(id: DocumentID) async {
        guard let original = document(id: id), original.isContentLoaded, let url = original.fileURL else { return }
        let request = UUID()
        diskReads[id] = request
        let snapshot = await Self.readFile(url, asAsset: original.isAssetPlaceholder)
        guard diskReads[id] == request else { return }
        diskReads[id] = nil
        guard !Task.isCancelled, let index = indices[id], documents[index].fileURL == url,
              documents[index].isAssetPlaceholder == original.isAssetPlaceholder else { return }
        reconcileDisk(at: index, with: snapshot)
    }

    private func reconcileDisk(at index: Int, with snapshot: DocumentDiskSnapshot) {
        let before = documents[index]
        let protectingInput = hasUncommittedInput?(before.id) == true
        documents[index].reconcileDiskContents(snapshot, hasUncommittedInput: protectingInput)
        events.emit(diskEvents(before: before, after: documents[index]))
    }

    package func resolveDiskChange(id: DocumentID, keepingLocal: Bool) {
        guard let index = indices[id] else { return }
        diskReads[id] = nil
        let before = documents[index]
        documents[index].resolveDiskChange(keepingLocal: keepingLocal)
        events.emit(diskEvents(before: before, after: documents[index]))
    }

    package func validateMove(from source: URL, to destination: URL) throws {
        try validateDiskWrite(to: source)
        try validateDiskWrite(to: destination)
        for document in documents {
            guard let newURL = Self.relocatedURL(document.fileURL, from: source, to: destination),
                  let existing = openDocument(at: newURL), existing.id != document.id else { continue }
            throw FileAlreadyOpen(fileName: existing.displayName)
        }
    }

    package func relocateFiles(from source: URL, to destination: URL) {
        guard source.path != destination.path else { return }
        var changes: [EditorEvent] = []
        for index in documents.indices {
            let before = documents[index]
            guard let url = Self.relocatedURL(before.fileURL, from: source, to: destination) else { continue }
            diskReads[before.id] = nil
            documents[index].relocate(to: url)
            changes.append(.documentFileURLChanged(before.id))
            changes.append(contentsOf: diskEvents(before: before, after: documents[index]))
        }
        events.emit(changes)
    }

    package func markFilesTrashed(at path: URL) {
        var changes: [EditorEvent] = []
        for index in documents.indices {
            let before = documents[index]
            guard let url = before.fileURL,
                  url.standardizedFileURL.pathComponents.starts(with: path.standardizedFileURL.pathComponents) else { continue }
            diskReads[before.id] = nil
            documents[index].reconcileDiskContents(.missing)
            changes.append(contentsOf: diskEvents(before: before, after: documents[index]))
        }
        events.emit(changes)
    }

    private func diskEvents(before: Document, after: Document) -> [EditorEvent] {
        var changes: [EditorEvent] = []
        if before.revision != after.revision {
            changes.append(.documentContentChanged(id: after.id, revision: after.revision))
        }
        if before.language != after.language || before.languageSource != after.languageSource {
            changes.append(.documentLanguageChanged(after.id))
        }
        if before.diskState != after.diskState || before.isModified != after.isModified {
            changes.append(.documentDiskStateChanged(after.id))
        }
        return changes
    }

    private nonisolated static func readFile(_ url: URL, asAsset: Bool) async -> DocumentDiskSnapshot {
        await Task.detached(priority: .utility) { DocumentDiskSnapshot(url: url, asAsset: asAsset) }.value
    }

    private static func relocatedURL(_ url: URL?, from source: URL, to destination: URL) -> URL? {
        guard let components = url?.standardizedFileURL.pathComponents else { return nil }
        let base = source.standardizedFileURL.pathComponents
        guard components.starts(with: base) else { return nil }
        return components.dropFirst(base.count).reduce(destination) { $0.appendingPathComponent($1) }
    }

    private static func contains(_ url: URL, in directory: URL) -> Bool {
        url.standardizedFileURL.pathComponents.starts(with: directory.standardizedFileURL.pathComponents)
            || url.resolvingSymlinksInPath().pathComponents.starts(with: directory.resolvingSymlinksInPath().pathComponents)
    }

    // Remove this pane's reference. The caller handles save confirmation for
    // dirty documents whose final reference would disappear.
    package func closeDocument(id: DocumentID, in paneID: PaneID? = nil) {
        let target = paneID ?? paneTree.focusedPaneID
        guard let tab = paneTree.pane(id: target)?.tabs.first(where: { $0.documentID == id }) else { return }
        updatePaneTree { $0.closeTab(tab.id, in: target) }
    }

    func installRestoredLayout(_ layout: EditorPaneTree, with restoredDocuments: [Document]) -> Bool {
        guard !documents.contains(where: \.isModified) else { return false }
        var updated = layout
        let byID = Dictionary(uniqueKeysWithValues: restoredDocuments.map { ($0.id, $0) })
        let materialized = Self.materializeActiveDocuments(in: &updated, lookup: { byID[$0] })
        let loaded = Dictionary(uniqueKeysWithValues: materialized.map { ($0.id, $0) })
        let references = updated.referencedDocumentIDs
        guard !references.isEmpty else { return false }
        let survivors = restoredDocuments.filter { references.contains($0.id) }.map { loaded[$0.id] ?? $0 }
        install(updated, opening: survivors, restoring: true)
        return true
    }

    private static func materializeActiveDocuments(
        in tree: inout EditorPaneTree, lookup: (DocumentID) -> Document?
    ) -> [Document] {
        var loaded: [Document] = []
        var loadedIDs: Set<DocumentID> = []
        for pane in tree.allPanes {
            while let id = tree.activeDocumentID(in: pane.id), var document = lookup(id),
                  !document.isContentLoaded, !loadedIDs.contains(id) {
                do {
                    try document.loadContent()
                    loaded.append(document)
                    loadedIDs.insert(id)
                } catch {
                    // Remove the unreadable file from every pane and let the
                    // reducer select the next tab or promote a surviving branch.
                    for referencing in tree.allPanes {
                        if let tab = referencing.tabs.first(where: { $0.documentID == id }) {
                            tree.closeTab(tab.id, in: referencing.id)
                        }
                    }
                }
            }
        }
        return loaded
    }

    private func openDocument(at url: URL) -> Document? {
        let path = url.standardizedFileURL
        return documents.first { $0.fileURL?.standardizedFileURL == path }
    }

    private func open(
        _ document: Document, in paneID: PaneID?, inNewTab: Bool, materialized: Bool = false
    ) -> Document {
        var updated = paneTree
        updated.openDocument(document.id, in: paneID, inNewTab: inNewTab) { id in
            guard let previous = self.document(id: id) else { return false }
            return previous.fileURL == nil && !previous.isModified && !previous.isStreaming
        }
        install(updated, opening: indices[document.id] == nil ? [document] : [],
                materialized: materialized ? [document] : [])
        return document
    }

    private func install(
        _ updated: EditorPaneTree, opening added: [Document] = [], materialized: [Document] = [],
        restoring: Bool = false
    ) {
        let previous = paneTree
        guard updated != previous || !added.isEmpty || !materialized.isEmpty else { return }
        let references = updated.referencedDocumentIDs
        let removed = documents.map(\.id).filter { !references.contains($0) }
        for id in removed { diskReads[id] = nil }
        for document in materialized {
            if let index = indices[document.id] { documents[index] = document }
        }
        if restoring {
            documents = added
        } else if added.count == 1, removed.count == 1, let index = indices[removed[0]] {
            documents[index] = added[0]
        } else if !removed.isEmpty || !added.isEmpty {
            documents.removeAll { !references.contains($0.id) }
            documents.append(contentsOf: added)
        }
        if restoring || !removed.isEmpty || !added.isEmpty {
            indices = Dictionary(uniqueKeysWithValues: documents.enumerated().map { ($0.element.id, $0.offset) })
        }
        paneTree = updated

        let opened = added.filter(\.isContentLoaded) + materialized
        var changes = removed.map(EditorEvent.documentClosed) + opened.map { .documentOpened($0.id) }
        if previous.root != updated.root { changes.append(.paneLayoutChanged) }
        if previous.focusedPaneID != updated.focusedPaneID {
            changes.append(.paneFocusChanged(paneID: updated.focusedPaneID, documentID: updated.focusedDocumentID))
        }
        if previous.focusedDocumentID != updated.focusedDocumentID {
            changes.append(.activeDocumentChanged(updated.focusedDocumentID))
        }
        events.emit(changes)
    }
}

private struct FileAlreadyOpen: LocalizedError {
    let fileName: String

    var errorDescription: String? { "\(fileName) is already open in another tab." }
}

private struct WorkspaceDiskChangeInProgress: LocalizedError {
    var errorDescription: String? { "Files in this workspace are being updated. Try saving again in a moment." }
}
