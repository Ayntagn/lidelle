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

final class SyntaxCancellation: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)

    var isCancelled: Bool { flag.withLock { $0 } }

    func cancel() { flag.withLock { $0 = true } }

    func check() throws {
        if isCancelled { throw CancellationError() }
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

    private struct Request: Sendable {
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

    private struct SnapshotRequest: Sendable {
        let document: Document
        let cancellation: SyntaxCancellation
        let reply: CheckedContinuation<TreeSitterHighlightSnapshot?, Never>
    }

    private struct Work: Sendable {
        var queuedUpdate: Request?
        var queuedSnapshots: [UUID: SnapshotRequest] = [:]
        var parses: [UUID: SyntaxCancellation] = [:]

        var isEmpty: Bool { queuedUpdate == nil && queuedSnapshots.isEmpty && parses.isEmpty }
    }

    private let queue: DispatchQueue
    private let worker: Worker
    private let pending = OSAllocatedUnfairLock(initialState: [SessionKey: Work]())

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
            if requests[key]?.queuedUpdate != nil {
                requests[key]?.queuedUpdate?.append(document, edit: edit,
                                                   previousHighlightRevision: previousHighlightRevision,
                                                   completion: completion)
                return
            }
            let request = Request(baseRevision: document.revision - 1, document: document, edit: edit,
                                  previousHighlightRevision: previousHighlightRevision, completion: completion)
            requests[key, default: Work()].queuedUpdate = request
            queue.async { [self, ticket = request.id] in
                let cancellation = SyntaxCancellation()
                let next = pending.withLock { requests -> Request? in
                    guard let request = requests[key]?.queuedUpdate, request.id == ticket else { return nil }
                    requests[key]?.queuedUpdate = nil
                    requests[key]?.parses[ticket] = cancellation
                    return request
                }
                guard let next else { return }
                let outcome = Result {
                    try worker.update(next.document, key: key, edit: next.edit, baseRevision: next.baseRevision,
                                      previousHighlightRevision: next.previousHighlightRevision,
                                      cancellation: cancellation)
                }
                if cancellation.isCancelled {
                    _ = finishParse(ticket, for: key)
                    return
                }
                DispatchQueue.main.async { [self, completion = next.completion] in
                    if finishParse(ticket, for: key) { completion(outcome) }
                }
            }
        }
    }

    func remove(_ id: DocumentID, owner: UUID? = nil) {
        let key = SessionKey(documentID: id, owner: owner)
        let retired = pending.withLock { work in
            let removed = work.removeValue(forKey: key)
            if let removed {
                for cancellation in removed.parses.values { cancellation.cancel() }
            }
            worker.remove(key)
            return removed
        }
        if let retired {
            for request in retired.queuedSnapshots.values { request.reply.resume(returning: nil) }
        }
    }

    // Register symbol work on the same actor as SyntaxService.invalidate so
    // a tab switch can see and cancel the request before this call suspends.
    @MainActor
    func treeSnapshot(for document: Document, owner: UUID? = nil) async -> TreeSitterHighlightSnapshot? {
        let key = SessionKey(documentID: document.id, owner: owner)
        let ticket = UUID()
        let cancellation = SyntaxCancellation()
        return await withTaskCancellationHandler {
            return await withCheckedContinuation { reply in
                let enqueued = pending.withLock { work in
                    guard !cancellation.isCancelled else { return false }
                    work[key, default: Work()].queuedSnapshots[ticket] =
                        SnapshotRequest(document: document, cancellation: cancellation, reply: reply)
                    queue.async { [self] in
                        let next = pending.withLock { work -> SnapshotRequest? in
                            guard let request = work[key]?.queuedSnapshots.removeValue(forKey: ticket) else { return nil }
                            work[key]?.parses[ticket] = request.cancellation
                            return request
                        }
                        guard let next else { return }
                        let tree = worker.treeSnapshot(for: next.document, key: key, cancellation: next.cancellation)
                        next.reply.resume(returning: finishParse(ticket, for: key) ? tree : nil)
                    }
                    return true
                }
                if !enqueued { reply.resume(returning: nil) }
            }
        } onCancel: {
            cancellation.cancel()
            let request = pending.withLock { work in
                let removed = work[key]?.queuedSnapshots.removeValue(forKey: ticket)
                if work[key]?.isEmpty == true { work[key] = nil }
                return removed
            }
            request?.reply.resume(returning: nil)
        }
    }

    private func finishParse(_ ticket: UUID, for key: SessionKey) -> Bool {
        pending.withLock { work in
            guard let cancellation = work[key]?.parses.removeValue(forKey: ticket) else { return false }
            if work[key]?.isEmpty == true { work[key] = nil }
            return !cancellation.isCancelled
        }
    }

    struct ParsedSyntax: Sendable {
        let snapshot: SyntaxSnapshot
        let damage: [NSRange]
        let retainedBytes: Int
    }

    /// Parse sessions are mutated only on the worker queue. The lock lets
    /// hibernation unlink an owning reference without waiting for other parses.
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

            func apply(_ edit: SyntaxEdit, document: Document, baseRevision: Int,
                       cancellation: SyntaxCancellation) throws -> [NSRange] {
                switch self {
                case let .treeSitter(session):
                    return try session.applyEdit(edit, content: document.content, revision: document.revision,
                                                 baseRevision: baseRevision, cancellation: cancellation)
                case let .lexer(session):
                    return [try session.applyEdit(edit, content: document.content, revision: document.revision,
                                                  baseRevision: baseRevision, cancellation: cancellation)]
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

            var retainedBytes: Int {
                switch self {
                case let .treeSitter(session): return session.estimatedRetainedBytes
                case let .lexer(session): return session.estimatedRetainedBytes
                }
            }
        }

        // Cleanup may release an entry on a utility thread. It never mutates it.
        private struct Entry: @unchecked Sendable {
            let session: Session
            var damage: [NSRange]
        }

        private let registry: LanguageRegistry
        private let entries = OSAllocatedUnfairLock(initialState: [SessionKey: Entry]())

        init(registry: LanguageRegistry) {
            self.registry = registry
        }

        func update(_ document: Document, key: SessionKey, edit: SyntaxEdit?, baseRevision: Int,
                    previousHighlightRevision: Int?, cancellation: SyntaxCancellation) throws -> ParsedSyntax {
            try cancellation.check()
            let prepareFolds = document.content.utf8.count < SyntaxService.backgroundFoldThreshold
            if let edit, var entry = entries.withLock({ $0[key] }), entry.session.matchesLanguage(of: document),
               entry.session.revision == baseRevision {
                do {
                    let previousDamage = previousHighlightRevision == entry.session.revision
                        ? [] : entry.damage.map(edit.translating)
                    let damage = try entry.session.apply(edit, document: document, baseRevision: baseRevision,
                                                         cancellation: cancellation)
                    entry.damage = merge(previousDamage + damage)
                    return try publish(entry, for: key, prepareFolds: prepareFolds, cancellation: cancellation)
                } catch TreeSitterError.invalidEdit {
                    // Coalesced edits or missed revisions can require a full scan.
                }
            }

            try entries.withLock {
                try cancellation.check()
                $0[key] = nil
            }
            let session: Session
            if let lexer = ResumableLexerSession(language: document.language, content: document.content,
                                                  revision: document.revision, cancellation: cancellation) {
                session = .lexer(lexer)
            } else {
                session = .treeSitter(try TreeSitterDocumentSession(language: document.language, content: document.content,
                                                                   revision: document.revision, registry: registry,
                                                                   usesTSX: document.usesTSXGrammar,
                                                                   cancellation: cancellation))
            }
            let damage = [NSRange(location: 0, length: document.content.utf16.count)]
            return try publish(Entry(session: session, damage: damage), for: key, prepareFolds: prepareFolds,
                               cancellation: cancellation)
        }

        private func publish(_ entry: Entry, for key: SessionKey, prepareFolds: Bool,
                             cancellation: SyntaxCancellation) throws -> ParsedSyntax {
            try cancellation.check()
            let snapshot = entry.session.snapshot(prepareFolds: prepareFolds)
            try entries.withLock {
                try cancellation.check()
                $0[key] = entry
            }
            return ParsedSyntax(snapshot: snapshot, damage: entry.damage,
                                retainedBytes: entry.session.retainedBytes + entry.damage.capacity * MemoryLayout<NSRange>.stride)
        }

        func remove(_ key: SessionKey) {
            if let retired = entries.withLock({ $0.removeValue(forKey: key) }) {
                DispatchQueue.global(qos: .utility).async { withExtendedLifetime(retired) {} }
            }
        }

        func treeSnapshot(for document: Document, key: SessionKey, cancellation: SyntaxCancellation) -> TreeSitterHighlightSnapshot? {
            guard !cancellation.isCancelled else { return nil }
            if let session = entries.withLock({ $0[key] })?.session, session.revision == document.revision,
               session.matchesLanguage(of: document), case let .treeSitter(tree) = session {
                return tree.snapshot()
            }
            return try? TreeSitterDocumentSession(language: document.language, content: document.content,
                                                  revision: document.revision, registry: registry,
                                                  usesTSX: document.usesTSXGrammar,
                                                  cancellation: cancellation).snapshot()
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
