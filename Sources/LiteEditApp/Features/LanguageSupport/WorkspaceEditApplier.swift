import Foundation
import LiteEditCore
import LiteEditEditor
import LiteEditLSP

@MainActor
struct WorkspaceEditApplier {
    struct Snapshot: Sendable {
        fileprivate let openFiles: [String: [Document]]
        fileprivate let capturedAt: Date
    }

    private struct Change: Sendable {
        let url: URL
        let original: Data?
        let openDocument: Document?
        let replacement: String
        let edits: [ResolvedLSPTextEdit]

        var uri: String { LSPFileURI.encode(url) }
    }

    private struct EditFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let documents: DocumentStore
    let editor: EditorViewController

    func snapshot() -> Snapshot {
        let capturedAt = Date()
        let openFiles = Dictionary(grouping: documents.documents.filter { $0.fileURL != nil }) {
            $0.fileURL.map(LSPFileURI.encode) ?? ""
        }
        return Snapshot(openFiles: openFiles, capturedAt: capturedAt)
    }

    func apply(_ edit: LSPWorkspaceEdit, to snapshot: Snapshot, actionName: String,
               isCurrent: () -> Bool) async throws -> [URL] {
        let plan = try await Task.detached(priority: .userInitiated) {
            try Self.prepare(edit, from: snapshot)
        }.value
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }

        let current = self.snapshot().openFiles
        for change in plan {
            try documents.validateDiskWrite(to: change.url)
            let open = current[change.uri] ?? []
            if let original = change.openDocument {
                guard open.count == 1, let document = open.first,
                      document.id == original.id, document.revision == original.revision else {
                    throw Self.changed(change.url)
                }
            } else {
                guard open.isEmpty, try Data(contentsOf: change.url) == change.original else {
                    throw Self.changed(change.url)
                }
            }
        }
        // Commit on the same actor as editor/store events so the checked buffers
        // cannot change between validation and publication.
        var written: [(Change, Data)] = []
        do {
            for change in plan {
                guard let original = change.original else { continue }
                guard try Data(contentsOf: change.url) == original else { throw Self.changed(change.url) }
                let replacement = Data(change.replacement.utf8)
                try replacement.write(to: change.url, options: .atomic)
                written.append((change, replacement))
            }
            if let active = plan.first(where: { $0.openDocument?.id == documents.activeDocumentID }),
               let document = active.openDocument {
                let edits = active.edits.map { EditorTextEdit(range: $0.range, newText: $0.newText) }
                guard editor.applyTextEdits(edits, to: document.id, revision: document.revision,
                                            actionName: actionName) else {
                    throw Self.changed(active.url)
                }
            }
        } catch {
            var failedRestores: [String] = []
            for (change, replacement) in written.reversed() {
                do {
                    guard try Data(contentsOf: change.url) == replacement, let original = change.original else {
                        throw Self.changed(change.url)
                    }
                    try original.write(to: change.url, options: .atomic)
                } catch {
                    failedRestores.append(change.url.path)
                }
            }
            guard failedRestores.isEmpty else {
                throw EditFailure(message: "\(error.localizedDescription) Could not restore \(failedRestores.joined(separator: ", ")).")
            }
            throw error
        }

        for change in plan {
            if let document = change.openDocument, document.id != documents.activeDocumentID {
                documents.updateContent(id: document.id, content: change.replacement)
            }
        }
        return written.map { $0.0.url }
    }

    private nonisolated static func prepare(_ edit: LSPWorkspaceEdit, from snapshot: Snapshot) throws -> [Change] {
        var changes: [Change] = []
        var seen: Set<String> = []
        for entry in try edit.textDocumentEdits() {
            guard let url = LSPFileURI.decode(entry.textDocument.uri),
                  seen.insert(LSPFileURI.encode(url)).inserted else {
                throw EditFailure(message: "gopls returned an invalid or duplicate file in its workspace edit.")
            }
            if entry.edits.isEmpty { continue }
            let open = snapshot.openFiles[LSPFileURI.encode(url)] ?? []
            guard open.count < 2 else {
                throw EditFailure(message: "Close the duplicate tabs for \(url.lastPathComponent) and retry the edit.")
            }
            let document = open.first
            if let version = entry.textDocument.version {
                // gopls uses version zero for files read directly from disk.
                guard version == (document?.revision ?? 0) else { throw changed(url) }
            }

            let original: Data?
            let content: String
            if let document {
                original = nil
                content = document.content
            } else {
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                guard properties.isRegularFile == true, let modifiedAt = properties.contentModificationDate,
                      modifiedAt <= snapshot.capturedAt else { throw changed(url) }
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw EditFailure(message: "\(url.lastPathComponent) is not a UTF-8 text file.")
                }
                original = data
                content = text
            }
            let edits = try LSPTextEditApplier.resolve(textEdits: entry.edits, in: content)
            let replacement = LSPTextEditApplier.apply(resolvedEdits: edits, to: content)
            guard !content.utf8.elementsEqual(replacement.utf8) else { continue }
            changes.append(Change(url: url, original: original, openDocument: document,
                                  replacement: replacement, edits: edits))
        }
        return changes
    }

    private nonisolated static func changed(_ url: URL) -> EditFailure {
        EditFailure(message: "\(url.lastPathComponent) changed while gopls was preparing the edit. Try again.")
    }
}
