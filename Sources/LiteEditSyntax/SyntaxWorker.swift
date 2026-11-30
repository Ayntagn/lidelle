import Foundation
import LiteEditCore
import os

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
    typealias Completion = @MainActor @Sendable (Result<ParsedSyntax, Error>) -> Void

    private struct Request {
        let id = UUID()
        let baseRevision: Int
        var document: Document
        var edit: SyntaxEdit?
        var previousHighlightRevision: Int?
        var completion: Completion

        mutating func append(_ document: Document, edit: SyntaxEdit?, previousHighlightRevision: Int?,
                             completion: @escaping Completion) {
            if document.revision == self.document.revision + 1, document.language == self.document.language,
               document.usesTSXGrammar == self.document.usesTSXGrammar,
               let edit, let accumulated = self.edit {
                self.edit = accumulated.followed(by: edit, intermediate: self.document.content, updated: document.content)
            } else {
                self.edit = nil
            }
            self.document = document
            self.previousHighlightRevision = previousHighlightRevision
            self.completion = completion
        }
    }

    private let queue: DispatchQueue
    private let worker: Worker
    private let pending = OSAllocatedUnfairLock(initialState: [DocumentID: Request]())

    init(registry: LanguageRegistry, queue: DispatchQueue = DispatchQueue(label: "LiteEdit.Syntax", qos: .userInitiated)) {
        self.queue = queue
        worker = Worker(registry: registry)
    }

    static func supports(_ language: DocumentLanguage) -> Bool {
        LanguageRegistry.supports(language) || ResumableLexerSession.supports(language)
    }

    func update(
        _ document: Document, edit: SyntaxEdit?, previousHighlightRevision: Int?,
        completion: @escaping Completion
    ) {
        let id = document.id
        pending.withLock { requests in
            if requests[id] != nil {
                requests[id]?.append(document, edit: edit, previousHighlightRevision: previousHighlightRevision,
                                     completion: completion)
                return
            }
            let request = Request(baseRevision: document.revision - 1, document: document, edit: edit,
                                  previousHighlightRevision: previousHighlightRevision, completion: completion)
            requests[id] = request
            queue.async { [self, ticket = request.id] in
                let next = pending.withLock { requests in
                    requests[id]?.id == ticket ? requests.removeValue(forKey: id) : nil
                }
                guard let next else { return }
                let outcome = Result {
                    try worker.update(next.document, edit: next.edit, baseRevision: next.baseRevision,
                                      previousHighlightRevision: next.previousHighlightRevision)
                }
                DispatchQueue.main.async { next.completion(outcome) }
            }
        }
    }

    func remove(_ id: DocumentID) {
        pending.withLock { requests in
            requests[id] = nil
            queue.async { [worker] in worker.remove(id) }
        }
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

            func matchesLanguage(of document: Document) -> Bool {
                guard language == document.language else { return false }
                if case let .treeSitter(session) = self { return session.usesTSX == document.usesTSXGrammar }
                return true
            }

            func apply(_ edit: SyntaxEdit, document: Document, baseRevision: Int) throws -> [NSRange] {
                switch self {
                case let .treeSitter(session):
                    return try session.applyEdit(edit, content: document.content, revision: document.revision,
                                                 baseRevision: baseRevision)
                case let .lexer(session):
                    return [try session.applyEdit(edit, content: document.content, revision: document.revision,
                                                  baseRevision: baseRevision)]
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

        func update(_ document: Document, edit: SyntaxEdit?, baseRevision: Int,
                    previousHighlightRevision: Int?) throws -> ParsedSyntax {
            let prepareFolds = document.content.utf8.count < SyntaxService.backgroundFoldThreshold
            if let edit, var entry = entries[document.id], entry.session.matchesLanguage(of: document),
               entry.session.revision == baseRevision {
                do {
                    let previousDamage = previousHighlightRevision == entry.session.revision
                        ? [] : entry.damage.map(edit.translating)
                    let damage = try entry.session.apply(edit, document: document, baseRevision: baseRevision)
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
                                                                   revision: document.revision, registry: registry,
                                                                   usesTSX: document.usesTSXGrammar))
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
               session.matchesLanguage(of: document), case let .treeSitter(tree) = session {
                return tree.snapshot()
            }
            return try? TreeSitterDocumentSession(language: document.language, content: document.content,
                                                  revision: document.revision, registry: registry,
                                                  usesTSX: document.usesTSXGrammar).snapshot()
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
