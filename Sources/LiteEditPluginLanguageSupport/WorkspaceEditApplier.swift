import LiteEditPluginAPI
import LiteEditWorkspaceUI
import Foundation
import LiteEditCore
import LiteEditEditor
import LiteEditLSP

@MainActor
package struct WorkspaceEditApplier {
    package struct Snapshot: Sendable {
        fileprivate let openFiles: [String: [Document]]
        fileprivate let capturedAt: Date
    }

    private struct Change: Sendable {
        let url: URL
        let diskContents: Data?
        let openDocument: Document?
        let replacement: String
        let edits: [ResolvedLSPTextEdit]

        var uri: String { LSPFileURI.encode(url) }
    }

    private struct EditFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    package let documents: DocumentStore
    package let editor: EditorViewController

    package init(documents: DocumentStore, editor: EditorViewController) {
        self.documents = documents
        self.editor = editor
    }

    package func snapshot() -> Snapshot {
        let capturedAt = Date()
        let openFiles = Dictionary(grouping: documents.documents.filter { $0.fileURL != nil }) {
            $0.fileURL.map(LSPFileURI.encode) ?? ""
        }
        return Snapshot(openFiles: openFiles, capturedAt: capturedAt)
    }

    package func apply(_ edit: LSPWorkspaceEdit, to snapshot: Snapshot, actionName: String,
               isCurrent: () -> Bool) async throws -> [URL] {
        let worker = Task.detached(priority: .userInitiated) {
            try Self.prepare(edit, from: snapshot)
        }
        let plan = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        return try commit(plan, actionName: actionName, isCurrent: isCurrent)
    }

    package func preview(_ edit: LSPWorkspaceEdit, to snapshot: Snapshot, actionName: String,
                         isCurrent: @escaping () -> Bool,
                         didApply: @escaping ([URL]) async -> Void) async throws -> ReviewDiffContent {
        let worker = Task.detached(priority: .userInitiated) {
            let plan = try Self.prepare(edit, from: snapshot)
            var files: [FileDiff] = []
            var jumps: [String: ReviewLocation] = [:]
            var diskBytes: [URL: Data] = [:]
            for change in plan {
                try Task.checkCancellation()
                let original: String
                if let bytes = change.diskContents, let text = String(data: bytes, encoding: .utf8) {
                    original = text
                } else if let document = change.openDocument {
                    original = document.content
                    diskBytes[change.url] = try Data(contentsOf: change.url)
                } else {
                    throw Self.changed(change.url)
                }
                let diffs = try await DiskComparison.diff(disk: original, local: change.replacement)
                guard let diff = diffs.first else { continue }
                let path = change.url.path
                files.append(FileDiff(oldPath: path, newPath: path, hunks: diff.hunks))
                let selection = change.edits.first.flatMap { NavigationRange(utf16Range: $0.range, in: original) }
                jumps[path] = ReviewLocation(documentID: change.openDocument?.id, url: change.url, range: selection)
            }
            return (plan, files, jumps, diskBytes)
        }
        let (plan, files, jumps, diskBytes) = try await withTaskCancellationHandler(
            operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        _ = try validate(plan)
        guard !files.isEmpty else {
            throw EditFailure(message: L10n.text("This code action has no text changes to preview."))
        }
        return ReviewDiffContent(sections: files.map { DiffSection(file: $0) }, jumpLocations: jumps) {
            guard isCurrent() else { throw EditFailure(message: L10n.text("The code action is out of date. Request it again.")) }
            for (url, bytes) in diskBytes where try Data(contentsOf: url) != bytes {
                throw Self.changed(url)
            }
            let changed = try commit(plan, actionName: actionName, isCurrent: isCurrent)
            await didApply(changed)
        }
    }

    private func commit(_ plan: [Change], actionName: String, isCurrent: () -> Bool) throws -> [URL] {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }

        let deferred = try validate(plan)
        if !deferred.isEmpty {
            for id in deferred { _ = try documents.loadDocumentContent(id: id) }
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            // Loading emits store events. Revalidate identities and the bytes
            // read by the loader before publishing any edits.
            guard try validate(plan).isEmpty else {
                throw EditFailure(message: L10n.text("A restored tab could not be loaded for the workspace edit."))
            }
        }
        // Commit on the same actor as editor/store events so the checked buffers
        // cannot change between validation and publication.
        var written: [(Change, Data)] = []
        do {
            for change in plan {
                guard change.openDocument == nil, let original = change.diskContents else { continue }
                guard try Data(contentsOf: change.url) == original else { throw Self.changed(change.url) }
                let replacement = Data(change.replacement.utf8)
                try replacement.write(to: change.url, options: .atomic)
                written.append((change, replacement))
            }
            let groups = plan.compactMap { change -> EditorTextEditGroup? in
                guard let document = change.openDocument else { return nil }
                let edits = change.edits.map { EditorTextEdit(range: $0.range, newText: $0.newText) }
                return EditorTextEditGroup(documentID: document.id, revision: document.revision, edits: edits)
            }
            if !groups.isEmpty, !editor.applyTextEditGroups(groups, actionName: actionName),
               let open = plan.first(where: { $0.openDocument != nil }) {
                throw Self.changed(open.url)
            }
        } catch {
            var failedRestores: [String] = []
            for (change, replacement) in written.reversed() {
                do {
                    guard try Data(contentsOf: change.url) == replacement, let original = change.diskContents else {
                        throw Self.changed(change.url)
                    }
                    try original.write(to: change.url, options: .atomic)
                } catch {
                    failedRestores.append(change.url.path)
                }
            }
            guard failedRestores.isEmpty else {
                throw EditFailure(message: L10n.format("%@ Could not restore %@.", error.localizedDescription, failedRestores.joined(separator: ", ")))
            }
            throw error
        }
        return written.map { $0.0.url }
    }

    private func validate(_ plan: [Change]) throws -> [DocumentID] {
        let current = snapshot().openFiles
        var deferred: [DocumentID] = []
        for change in plan {
            try documents.validateDiskWrite(to: change.url)
            if let original = change.diskContents, try Data(contentsOf: change.url) != original {
                throw Self.changed(change.url)
            }
            let open = current[change.uri] ?? []
            guard let original = change.openDocument else {
                guard open.isEmpty else { throw Self.changed(change.url) }
                continue
            }
            guard open.count == 1, let document = open.first,
                  document.id == original.id, document.revision == original.revision,
                  documents.hasUncommittedInput?(document.id) != true else {
                throw Self.changed(change.url)
            }
            if !document.isContentLoaded {
                deferred.append(document.id)
            } else if let bytes = change.diskContents {
                guard let originalText = String(data: bytes, encoding: .utf8),
                      document.content.utf8.elementsEqual(originalText.utf8) else {
                    throw Self.changed(change.url)
                }
            }
        }
        return deferred
    }

    private nonisolated static func prepare(_ edit: LSPWorkspaceEdit, from snapshot: Snapshot) throws -> [Change] {
        var changes: [Change] = []
        var seen: Set<String> = []
        for entry in try edit.textDocumentEdits() {
            try Task.checkCancellation()
            guard let url = LSPFileURI.decode(entry.textDocument.uri),
                  seen.insert(LSPFileURI.encode(url)).inserted else {
                throw EditFailure(message: L10n.text("The language server returned an invalid or duplicate file in its workspace edit."))
            }
            if entry.edits.isEmpty { continue }
            let open = snapshot.openFiles[LSPFileURI.encode(url)] ?? []
            guard open.count < 2 else {
                throw EditFailure(message: L10n.format("Close the duplicate tabs for %@ and retry the edit.", url.lastPathComponent))
            }
            let document = open.first
            if let version = entry.textDocument.version {
                // gopls uses version zero for files read directly from disk.
                guard version == (document?.revision ?? 0) else { throw changed(url) }
            }

            let diskContents: Data?
            let content: String
            if let document, document.isContentLoaded {
                diskContents = nil
                content = document.content
            } else {
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                guard properties.isRegularFile == true, let modifiedAt = properties.contentModificationDate,
                      modifiedAt <= snapshot.capturedAt else { throw changed(url) }
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw EditFailure(message: L10n.format("%@ is not a UTF-8 text file.", url.lastPathComponent))
                }
                diskContents = data
                content = text
            }
            let edits = try LSPTextEditApplier.resolve(textEdits: entry.edits, in: content)
            let replacement = LSPTextEditApplier.apply(resolvedEdits: edits, to: content)
            guard !content.utf8.elementsEqual(replacement.utf8) else { continue }
            changes.append(Change(url: url, diskContents: diskContents, openDocument: document,
                                  replacement: replacement, edits: edits))
        }
        return changes
    }

    private nonisolated static func changed(_ url: URL) -> EditFailure {
        EditFailure(message: L10n.format("%@ changed while the language server was preparing the edit. Try again.", url.lastPathComponent))
    }
}
