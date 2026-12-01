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

package final class SyntaxWorker: Sendable {
    package static let shared = SyntaxWorker(registry: .shared)

    typealias Completion = @MainActor @Sendable (Result<ParsedSyntax, Error>) -> Void

    // Independent services can display the same document or a review snapshot.
    // One service may invalidate its parse while the other continues using it.
    private struct SessionKey: Hashable, Sendable {
        let documentID: DocumentID
        let owner: UUID?
    }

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
    private let pending = OSAllocatedUnfairLock(initialState: [SessionKey: Request]())

    init(registry: LanguageRegistry, queue: DispatchQueue = DispatchQueue(label: "LiteEdit.Syntax", qos: .userInitiated)) {
        self.queue = queue
        worker = Worker(registry: registry)
    }

    static func supports(_ language: DocumentLanguage) -> Bool {
        LanguageRegistry.supports(language) || ResumableLexerSession.supports(language)
    }

    func update(
        _ document: Document, owner: UUID? = nil, edit: SyntaxEdit?, previousHighlightRevision: Int?,
        completion: @escaping Completion
    ) {
        let key = SessionKey(documentID: document.id, owner: owner)
        pending.withLock { requests in
            if requests[key] != nil {
                requests[key]?.append(document, edit: edit, previousHighlightRevision: previousHighlightRevision,
                                     completion: completion)
                return
            }
            let request = Request(baseRevision: document.revision - 1, document: document, edit: edit,
                                  previousHighlightRevision: previousHighlightRevision, completion: completion)
            requests[key] = request
            queue.async { [self, ticket = request.id] in
                let next = pending.withLock { requests in
                    requests[key]?.id == ticket ? requests.removeValue(forKey: key) : nil
                }
                guard let next else { return }
                let outcome = Result {
                    try worker.update(next.document, key: key, edit: next.edit, baseRevision: next.baseRevision,
                                      previousHighlightRevision: next.previousHighlightRevision)
                }
                DispatchQueue.main.async { [completion = next.completion] in completion(outcome) }
            }
        }
    }

    func remove(_ id: DocumentID, owner: UUID? = nil) {
        let key = SessionKey(documentID: id, owner: owner)
        pending.withLock { requests in
            requests[key] = nil
            queue.async { [worker] in worker.remove(key) }
        }
    }

    func treeSnapshot(for document: Document, owner: UUID? = nil) async -> TreeSitterHighlightSnapshot? {
        let key = SessionKey(documentID: document.id, owner: owner)
        return await withCheckedContinuation { reply in
            queue.async { [worker] in reply.resume(returning: worker.treeSnapshot(for: document, key: key)) }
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
        private var entries: [SessionKey: Entry] = [:]

        init(registry: LanguageRegistry) {
            self.registry = registry
        }

        func update(_ document: Document, key: SessionKey, edit: SyntaxEdit?, baseRevision: Int,
                    previousHighlightRevision: Int?) throws -> ParsedSyntax {
            let prepareFolds = document.content.utf8.count < SyntaxService.backgroundFoldThreshold
            if let edit, var entry = entries[key], entry.session.matchesLanguage(of: document),
               entry.session.revision == baseRevision {
                do {
                    let previousDamage = previousHighlightRevision == entry.session.revision
                        ? [] : entry.damage.map(edit.translating)
                    let damage = try entry.session.apply(edit, document: document, baseRevision: baseRevision)
                    entry.damage = merge(previousDamage + damage)
                    entries[key] = entry
                    return ParsedSyntax(snapshot: entry.session.snapshot(prepareFolds: prepareFolds), damage: entry.damage)
                } catch TreeSitterError.invalidEdit {
                    // Coalesced edits or missed revisions can require a full scan.
                }
            }

            entries[key] = nil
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
            entries[key] = Entry(session: session, damage: damage)
            return ParsedSyntax(snapshot: session.snapshot(prepareFolds: prepareFolds), damage: damage)
        }

        func remove(_ key: SessionKey) {
            entries[key] = nil
        }

        func treeSnapshot(for document: Document, key: SessionKey) -> TreeSitterHighlightSnapshot? {
            if let session = entries[key]?.session, session.revision == document.revision,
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
