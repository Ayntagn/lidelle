import Foundation
import LiteEditCore

package struct SyntaxHighlightBatch: Sendable {
    package enum Stage: Sendable {
        case regex, treeSitter, resumableLexer
    }

    package let range: NSRange
    package let stage: Stage
    package let syntax: [SyntaxTokenSpan]
    package let semantic: [SemanticTokenSpan]
}

/// Used by the packaged executable's headless resource check.
package func validateBundledSyntaxQueries() throws -> [(grammar: String, decodeNanoseconds: UInt64)] {
    for language in DocumentLanguage.allCases where LanguageRegistry.supports(language) {
        _ = try LanguageRegistry.shared.grammar(for: language)
    }
    _ = try LanguageRegistry.shared.grammar(for: .typescript, usesTSX: true)
    return try ExternalGrammar.allCases.map { ($0.rawValue, try $0.load().decodeNanoseconds) }
}

@MainActor
package final class SyntaxService {
    nonisolated static let backgroundFoldThreshold = 65_536

    private struct State: Sendable {
        let revision: Int
        let language: DocumentLanguage
        let usesTSX: Bool
        let onFoldRegions: @MainActor @Sendable () -> Void
        let id = UUID()
        var previousHighlightRevision: Int?
        var snapshot: SyntaxSnapshot?
        var fallbackDamage: NSRange?
        var isParsing: Bool
        var keepsTreeSitterColors = false
        var retainedBytes = 0

        func matches(_ document: Document) -> Bool {
            revision == document.revision && language == document.language && usesTSX == document.usesTSXGrammar
        }
    }

    private struct FallbackFoldCache {
        let revision: Int
        let language: DocumentLanguage
        let tabWidth: Int
        var regions: [FoldRegion]?

        func matches(_ document: Document, tabWidth: Int) -> Bool {
            revision == document.revision && language == document.language && self.tabWidth == tabWidth
        }
    }

    let worker: SyntaxWorker
    private let workerOwner = UUID()
    private let semantics = SemanticHighlightStore()
    private var states: [DocumentID: State] = [:]
    private var fallbackFolds: [DocumentID: FallbackFoldCache] = [:]
    private var foldRequests: [DocumentID: Task<Void, Never>] = [:]

    package init(worker: SyntaxWorker = .shared) {
        self.worker = worker
    }

    deinit {
        for task in foldRequests.values { task.cancel() }
        for id in states.keys { worker.remove(id, owner: workerOwner) }
    }

    /// Returns the area that lost its semantic overlay when the revision changed.
    @discardableResult
    package func update(
        _ document: Document, edit: SyntaxEdit? = nil,
        onFoldRegions: @escaping @MainActor @Sendable () -> Void = {},
        onTreeSitter: @escaping @MainActor @Sendable ([NSRange]) -> Void
    ) -> NSRange? {
        let previous = states[document.id]
        guard previous?.matches(document) != true else { return nil }
        let supportsParsing = SyntaxWorker.supports(document.language)
        var state = State(revision: document.revision, language: document.language,
                          usesTSX: document.usesTSXGrammar,
                          onFoldRegions: onFoldRegions,
                          previousHighlightRevision: previous?.previousHighlightRevision,
                          isParsing: supportsParsing,
                          retainedBytes: previous?.retainedBytes ?? 0)
        foldRequests.removeValue(forKey: document.id)?.cancel()
        fallbackFolds[document.id] = nil
        let semanticDamage = semantics.remove(document.id).map { damage in edit?.translating(damage) ?? damage }
        let syntaxDamage = previous?.fallbackDamage
        if let edit, let previous, previous.revision + 1 == document.revision {
            state.fallbackDamage = union(syntaxDamage.map(edit.translating), semanticDamage)
            state.keepsTreeSitterColors = previous.language == document.language && previous.usesTSX == state.usesTSX
                && (previous.snapshot?.tree != nil || previous.keepsTreeSitterColors)
        }
        states[document.id] = state

        guard supportsParsing else {
            if let previous, SyntaxWorker.supports(previous.language) { worker.remove(document.id, owner: workerOwner) }
            return semanticDamage
        }

        let request = state.id
        worker.update(document, owner: workerOwner, edit: edit,
                      previousHighlightRevision: state.previousHighlightRevision) { [weak self, id = document.id] result in
            guard let self, var current = self.states[id], current.id == request else { return }
            current.isParsing = false
            switch result {
            case let .success(parsed):
                var damage = parsed.damage
                if let fallbackDamage = current.fallbackDamage { damage.append(fallbackDamage) }
                current.snapshot = parsed.snapshot
                current.fallbackDamage = nil
                current.retainedBytes = parsed.retainedBytes
                self.states[id] = current
                if let tree = parsed.snapshot.tree, tree.readyFoldRegions == nil {
                    self.prepareTreeFolds(tree, documentID: id, request: request)
                }
                onTreeSitter(damage)
            case let .failure(error):
                self.states[id] = current
                NSLog("LiteEdit syntax: %@", error.localizedDescription)
            }
        }
        return semanticDamage
    }

    package func invalidate(_ id: DocumentID) {
        states[id] = nil
        foldRequests.removeValue(forKey: id)?.cancel()
        fallbackFolds[id] = nil
        _ = semantics.remove(id)
        worker.remove(id, owner: workerOwner)
    }

    package func estimatedRetainedBytes(for document: Document) -> Int {
        let id = document.id
        var bytes = semantics.retainedBytes(for: id)
        bytes += (fallbackFolds[id]?.regions?.capacity ?? 0) * MemoryLayout<FoldRegion>.stride
        guard let state = states[id], SyntaxWorker.supports(state.language) else { return bytes }
        if let snapshot = state.snapshot {
            return bytes + state.retainedBytes + (snapshot.tree?.summaryRetainedBytes ?? 0)
        }
        // Before parsing completes, use a conservative input-size estimate so
        // a large parse can be canceled as soon as its tab is deactivated.
        let bytesPerInputByte = LanguageRegistry.supports(state.language) ? 48 : 12
        return bytes + max(state.retainedBytes, document.content.utf8.count * bytesPerInputByte)
    }

    private func snapshot(for document: Document) -> TreeSitterHighlightSnapshot? {
        guard let state = states[document.id], state.matches(document) else { return nil }
        return state.snapshot?.tree
    }

    package func foldRegions(for document: Document, tabWidth: Int = 4) -> [FoldRegion] {
        availableFoldRegions(for: document, tabWidth: tabWidth) ?? []
    }

    package func availableFoldRegions(for document: Document, tabWidth: Int = 4) -> [FoldRegion]? {
        if LanguageRegistry.supports(document.language) {
            return snapshot(for: document)?.readyFoldRegions
        }
        if let cached = fallbackFolds[document.id], cached.matches(document, tabWidth: tabWidth) {
            return cached.regions
        }
        let id = document.id
        foldRequests.removeValue(forKey: id)?.cancel()
        var cached = FallbackFoldCache(revision: document.revision, language: document.language, tabWidth: tabWidth)
        if document.content.utf8.count < Self.backgroundFoldThreshold {
            cached.regions = Self.computeFolds(for: document, tabWidth: tabWidth)
            fallbackFolds[id] = cached
            return cached.regions
        }

        fallbackFolds[id] = cached
        foldRequests[id] = Task.detached(priority: .utility) { [weak self] in
            // Wait briefly for a burst of edits before scanning the document.
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled else { return }
            let regions = Self.computeFolds(for: document, tabWidth: tabWidth)
            guard !Task.isCancelled else { return }
            await self?.publishFallbackFolds(regions, for: document, tabWidth: tabWidth)
        }
        return nil
    }

    private func prepareTreeFolds(_ tree: TreeSitterHighlightSnapshot, documentID: DocumentID, request: UUID) {
        foldRequests[documentID] = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled else { return }
            _ = tree.foldRegions()
            await self?.publishTreeFolds(for: documentID, request: request)
        }
    }

    private func publishTreeFolds(for id: DocumentID, request: UUID) {
        guard !Task.isCancelled, let state = states[id], state.id == request else { return }
        foldRequests[id] = nil
        state.onFoldRegions()
    }

    private nonisolated static func computeFolds(for document: Document, tabWidth: Int) -> [FoldRegion] {
        let text = document.content as NSString
        return document.language == .markdown
            ? FallbackFolds.markdown(text) : FallbackFolds.indentation(text, tabWidth: tabWidth)
    }

    private func publishFallbackFolds(_ regions: [FoldRegion], for document: Document, tabWidth: Int) {
        guard !Task.isCancelled, var cached = fallbackFolds[document.id],
              cached.matches(document, tabWidth: tabWidth) else { return }
        cached.regions = regions
        fallbackFolds[document.id] = cached
        foldRequests[document.id] = nil
        states[document.id]?.onFoldRegions()
    }

    package func selectionAncestors(for document: Document, containing range: NSRange) -> [NSRange] {
        snapshot(for: document)?.selectionAncestors(containing: range) ?? []
    }

    package func documentSymbols(for document: Document) async -> [SyntaxDocumentSymbol] {
        let request = states[document.id]?.id
        let tree: TreeSitterHighlightSnapshot?
        if LanguageRegistry.supports(document.language) {
            if let cached = snapshot(for: document) { tree = cached }
            else { tree = await worker.treeSnapshot(for: document, owner: workerOwner) }
        } else {
            tree = nil
        }
        guard !Task.isCancelled, request == nil || states[document.id]?.id == request else { return [] }
        let extraction = Task.detached(priority: .userInitiated) {
            tree?.documentSymbols() ?? FallbackDocumentSymbols.extract(from: document)
        }
        let symbols = await withTaskCancellationHandler {
            await extraction.value
        } onCancel: {
            extraction.cancel()
        }
        guard !Task.isCancelled, request == nil || states[document.id]?.id == request else { return [] }
        return symbols
    }

    package func hoverDeclarations(for document: Document,
                                   reference: LocalSymbolHoverResolver.Reference) async -> [LocalSymbolHoverResolver.Declaration] {
        guard LocalSymbolHoverResolver.supports(document.language) else { return [] }
        let request = states[document.id]?.id
        let tree: TreeSitterHighlightSnapshot?
        if let cached = snapshot(for: document) {
            tree = cached
        } else if LanguageRegistry.supports(document.language) {
            tree = await worker.treeSnapshot(for: document, owner: workerOwner)
        } else {
            tree = nil
        }
        guard !Task.isCancelled, request == nil || states[document.id]?.id == request else { return [] }
        let lookup = Task.detached(priority: .userInitiated) {
            if let tree {
                return tree.hoverDeclarations(for: reference, at: document.fileURL, language: document.language,
                                              near: reference.range.location)
            }
            return LocalSymbolHoverResolver.parse(document.content, url: document.fileURL, language: document.language,
                                                  reference: reference, deadline: .now + .milliseconds(70))
        }
        let declarations = await withTaskCancellationHandler {
            await lookup.value
        } onCancel: {
            lookup.cancel()
        }
        guard !Task.isCancelled, request == nil || states[document.id]?.id == request else { return [] }
        return declarations
    }

    package func stickyHeaders(for document: Document, at offset: Int) -> [StickyScopeHeader] {
        readyStickyHeaders(for: document, at: offset) ?? []
    }

    /// An unavailable snapshot keeps the current overlay until the new tree arrives.
    package func readyStickyHeaders(for document: Document, at offset: Int) -> [StickyScopeHeader]? {
        if offset == 0 { return [] }
        if let tree = snapshot(for: document) { return tree.stickyHeaders(at: offset) }
        return isAwaitingTreeSitter(for: document) ? nil : []
    }

    package func isAwaitingTreeSitter(for document: Document) -> Bool {
        guard LanguageRegistry.supports(document.language) else { return false }
        guard let state = states[document.id], state.matches(document) else { return true }
        return state.isParsing
    }

    package func shouldHoldTreeSitterColors(for document: Document) -> Bool {
        guard let state = states[document.id], state.matches(document) else { return false }
        return state.snapshot == nil && state.keepsTreeSitterColors
    }

    package func readyEnclosingSymbols(for document: Document, at offset: Int) -> [DocumentSymbol]? {
        if let tree = snapshot(for: document) { return tree.enclosingDocumentSymbol(at: offset).map { [$0] } ?? [] }
        return isAwaitingTreeSitter(for: document) ? nil : []
    }

    package func bracketTokens(for document: Document, in range: NSRange) -> [BracketTokenSpan] {
        snapshot(for: document)?.bracketTokens(in: range) ?? []
    }

    package func bracketPair(for document: Document, at offset: Int) -> BracketPairMatch? {
        snapshot(for: document)?.bracketPair(at: offset)
    }

    package func highlights(for document: Document, in requestedRange: NSRange) -> SyntaxHighlightBatch {
        let text = document.content as NSString
        guard requestedRange.fits(in: text.length), text.length > 0 else {
            return SyntaxHighlightBatch(range: NSRange(), stage: .regex, syntax: [], semantic: [])
        }
        let range = text.lineRange(for: requestedRange)
        let state = states[document.id].flatMap { $0.matches(document) ? $0 : nil }
        if let snapshot = state?.snapshot {
            return batch(for: document, range: range, stage: snapshot.stage, tokens: snapshot.tokens(in: range))
        }

        var tokens: [SyntaxTokenSpan] = []
        RegexSyntaxEngine.cached(for: document.language).enumerateLineTokens(in: document.content, range: range) {
            tokens.append($0)
        }
        if var state, SyntaxWorker.supports(document.language) {
            state.fallbackDamage = union(state.fallbackDamage, range)
            states[document.id] = state
        }
        return batch(for: document, range: range, stage: .regex, tokens: tokens)
    }

    /// Prepare updates on a worker and drop them if the document changes again
    /// before they can be painted. Scrolling can query the same snapshot directly.
    package func prepareTreeSitterHighlights(
        for document: Document, ranges: [NSRange],
        completion: @escaping @MainActor @Sendable ([SyntaxHighlightBatch]) -> Void
    ) {
        guard !ranges.isEmpty, let state = states[document.id], state.matches(document),
              let snapshot = state.snapshot else { return }
        let request = state.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let spans = ranges.map { ($0, snapshot.tokens(in: $0)) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.states[document.id]?.id == request else { return }
                completion(spans.map { range, tokens in
                    self.batch(for: document, range: range, stage: snapshot.stage, tokens: tokens)
                })
            }
        }
    }

    package func acknowledgeTreeSitterHighlights(for document: Document) {
        guard var state = states[document.id], state.matches(document), state.snapshot != nil else { return }
        state.previousHighlightRevision = document.revision
        states[document.id] = state
    }

    @discardableResult
    package func setSemanticTokens(_ tokens: [SemanticTokenSpan], for document: Document) -> NSRange? {
        guard states[document.id]?.matches(document) == true else { return nil }
        return semantics.replace(tokens, id: document.id, length: document.content.utf16.count)
    }

    private func batch(
        for document: Document, range: NSRange, stage: SyntaxHighlightBatch.Stage, tokens: [SyntaxTokenSpan]
    ) -> SyntaxHighlightBatch {
        let semantic = states[document.id]?.matches(document) == true
            ? semantics.tokens(for: document.id, in: range) : []
        return SyntaxHighlightBatch(range: range, stage: stage, syntax: tokens, semantic: semantic)
    }
}
