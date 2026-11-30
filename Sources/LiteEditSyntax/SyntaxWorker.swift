import Foundation
import LiteEditCore

enum SyntaxSnapshot: Sendable {
    case treeSitter(TreeSitterHighlightSnapshot)
    case lexer(LexerSnapshot)

    var stage: SyntaxHighlightBatch.Stage {
        switch self {
        case .treeSitter: return .treeSitter
        case .lexer: return .resumableLexer
        }
    }

    func tokens(in range: NSRange) -> [SyntaxTokenSpan] {
        switch self {
        case let .treeSitter(tree): return tree.tokens(in: range)
        case let .lexer(lexer): return lexer.tokens(in: range)
        }
    }

    var tree: TreeSitterHighlightSnapshot? {
        if case let .treeSitter(tree) = self { return tree }
        return nil
    }
}

final class SyntaxWorker: Sendable {
    private let queue = DispatchQueue(label: "LiteEdit.Syntax", qos: .userInitiated)
    private let worker: Worker

    init(registry: LanguageRegistry) {
        worker = Worker(registry: registry)
    }

    static func supports(_ language: DocumentLanguage) -> Bool {
        LanguageRegistry.supports(language) || ResumableLexerSession.supports(language)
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

    func treeSnapshot(for document: Document) async -> TreeSitterHighlightSnapshot? {
        await withCheckedContinuation { reply in
            queue.async { [worker] in reply.resume(returning: worker.treeSnapshot(for: document)) }
        }
    }

    struct ParsedSyntax: Sendable {
        let snapshot: SyntaxSnapshot
        let damage: [NSRange]
    }

    /// Mutable parser and lexer sessions remain on the worker queue.
    private final class Worker: @unchecked Sendable {
        private enum Session {
            case treeSitter(TreeSitterDocumentSession)
            case lexer(ResumableLexerSession)

            var language: DocumentLanguage {
                switch self {
                case let .treeSitter(session): return session.language
                case let .lexer(session): return session.language
                }
            }

            var revision: Int {
                switch self {
                case let .treeSitter(session): return session.revision
                case let .lexer(session): return session.revision
                }
            }

            func apply(_ edit: SyntaxEdit, document: Document) throws -> [NSRange] {
                switch self {
                case let .treeSitter(session):
                    return try session.applyEdit(edit, content: document.content, revision: document.revision)
                case let .lexer(session):
                    return [try session.applyEdit(edit, content: document.content, revision: document.revision)]
                }
            }

            func snapshot(prepareFolds: Bool) -> SyntaxSnapshot {
                switch self {
                case let .treeSitter(session):
                    let tree = session.snapshot()
                    if prepareFolds { _ = tree.foldRegions() }
                    return .treeSitter(tree)
                case let .lexer(session):
                    return .lexer(session.snapshot())
                }
            }
        }

        private struct Entry {
            let session: Session
            var damage: [NSRange]
        }

        private let registry: LanguageRegistry
        private var entries: [DocumentID: Entry] = [:]

        init(registry: LanguageRegistry) {
            self.registry = registry
        }

        func update(_ document: Document, edit: SyntaxEdit?, previousHighlightRevision: Int?) throws -> ParsedSyntax {
            let prepareFolds = document.content.utf8.count < SyntaxService.backgroundFoldThreshold
            if let edit, var entry = entries[document.id], entry.session.language == document.language,
               entry.session.revision + 1 == document.revision {
                do {
                    let previousDamage = previousHighlightRevision == entry.session.revision
                        ? [] : entry.damage.map(edit.translating)
                    let damage = try entry.session.apply(edit, document: document)
                    entry.damage = merge(previousDamage + damage)
                    entries[document.id] = entry
                    return ParsedSyntax(snapshot: entry.session.snapshot(prepareFolds: prepareFolds), damage: entry.damage)
                } catch TreeSitterError.invalidEdit {
                    // Coalesced edits or missed revisions can require a full scan.
                }
            }

            entries[document.id] = nil
            let session: Session
            if let lexer = ResumableLexerSession(language: document.language, content: document.content,
                                                  revision: document.revision) {
                session = .lexer(lexer)
            } else {
                session = .treeSitter(try TreeSitterDocumentSession(language: document.language, content: document.content,
                                                                   revision: document.revision, registry: registry))
            }
            let damage = [NSRange(location: 0, length: document.content.utf16.count)]
            entries[document.id] = Entry(session: session, damage: damage)
            return ParsedSyntax(snapshot: session.snapshot(prepareFolds: prepareFolds), damage: damage)
        }

        func remove(_ id: DocumentID) {
            entries[id] = nil
        }

        func treeSnapshot(for document: Document) -> TreeSitterHighlightSnapshot? {
            if let session = entries[document.id]?.session, session.revision == document.revision,
               session.language == document.language, case let .treeSitter(tree) = session {
                return tree.snapshot()
            }
            return try? TreeSitterDocumentSession(language: document.language, content: document.content,
                                                  revision: document.revision, registry: registry).snapshot()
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
