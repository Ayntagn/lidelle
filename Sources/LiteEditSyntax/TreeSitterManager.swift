import Foundation
import LiteEditCore

final class TreeSitterManager: Sendable {
    private let queue = DispatchQueue(label: "LiteEdit.TreeSitter", qos: .userInitiated)
    private let worker: Worker

    init(registry: LanguageRegistry) {
        worker = Worker(registry: registry)
    }

    func update(
        _ document: Document, edit: SyntaxEdit?, previousHighlightRevision: Int?,
        completion: @escaping @MainActor @Sendable (Result<ParsedSyntax, Error>) -> Void
    ) {
        queue.async { [worker] in
            let outcome = Result {
                try worker.update(document, edit: edit, previousHighlightRevision: previousHighlightRevision)
            }
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    func remove(_ id: DocumentID) {
        queue.async { [worker] in worker.remove(id) }
    }

    struct ParsedSyntax: Sendable {
        let snapshot: TreeSitterHighlightSnapshot
        let damage: [NSRange]
    }

    /// Both the session dictionary and all mutable native handles stay on queue.
    private final class Worker: @unchecked Sendable {
        private struct Entry {
            let session: TreeSitterDocumentSession
            var damage: [NSRange]
        }

        private let registry: LanguageRegistry
        private var entries: [DocumentID: Entry] = [:]

        init(registry: LanguageRegistry) {
            self.registry = registry
        }

        func update(_ document: Document, edit: SyntaxEdit?, previousHighlightRevision: Int?) throws -> ParsedSyntax {
            if let edit, var entry = entries[document.id], entry.session.language == document.language,
               entry.session.revision + 1 == document.revision {
                do {
                    let previousDamage = previousHighlightRevision == entry.session.revision
                        ? [] : entry.damage.map(edit.translating)
                    let damage = try entry.session.applyEdit(edit, content: document.content, revision: document.revision)
                    entry.damage = merge(previousDamage + damage)
                    entries[document.id] = entry
                    return ParsedSyntax(snapshot: entry.session.snapshot(), damage: entry.damage)
                } catch TreeSitterError.invalidEdit {
                    // A coalesced TextKit edit or missed revision can fall back to a full snapshot.
                }
            }

            entries[document.id] = nil
            let session = try TreeSitterDocumentSession(language: document.language, content: document.content,
                                                       revision: document.revision, registry: registry)
            let damage = [NSRange(location: 0, length: document.content.utf16.count)]
            entries[document.id] = Entry(session: session, damage: damage)
            return ParsedSyntax(snapshot: session.snapshot(), damage: damage)
        }

        func remove(_ id: DocumentID) {
            entries[id] = nil
        }

        private func merge(_ ranges: [NSRange]) -> [NSRange] {
            var merged: [NSRange] = []
            for range in ranges.sorted(by: { $0.location < $1.location }) {
                if let last = merged.last, NSMaxRange(last) >= range.location {
                    merged[merged.count - 1] = NSUnionRange(last, range)
                } else {
                    merged.append(range)
                }
            }
            return merged
        }
    }
}
