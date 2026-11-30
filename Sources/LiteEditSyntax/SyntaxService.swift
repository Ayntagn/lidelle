import Foundation
import LiteEditCore

package struct SyntaxHighlightBatch: Sendable {
    package enum Stage: Sendable {
        case regex, treeSitter
    }

    package let range: NSRange
    package let stage: Stage
    package let syntax: [SyntaxTokenSpan]
    package let semantic: [SemanticTokenSpan]
}

/// Used by the packaged executable's headless resource check.
package func validateBundledSyntaxQueries() throws {
    for language in DocumentLanguage.allCases where LanguageRegistry.supports(language) {
        _ = try LanguageRegistry.shared.grammar(for: language)
    }
}

@MainActor
package final class SyntaxService {
    private struct State {
        let revision: Int
        let language: DocumentLanguage
        let id = UUID()
        var previousHighlightRevision: Int?
        var snapshot: TreeSitterHighlightSnapshot?
        var fallbackDamage: NSRange?

        func matches(_ document: Document) -> Bool {
            revision == document.revision && language == document.language
        }
    }

    private let manager = TreeSitterManager(registry: .shared)
    private let semantics = SemanticHighlightStore()
    private var states: [DocumentID: State] = [:]

    package init() {}

    /// Returns the area that lost its semantic overlay when the revision changed.
    @discardableResult
    package func update(
        _ document: Document, edit: SyntaxEdit? = nil,
        onTreeSitter: @escaping @MainActor @Sendable ([NSRange]) -> Void
    ) -> NSRange? {
        let previous = states[document.id]
        guard previous?.matches(document) != true else { return nil }
        var state = State(revision: document.revision, language: document.language,
                          previousHighlightRevision: previous?.previousHighlightRevision)
        let semanticDamage = semantics.remove(document.id)
        let syntaxDamage = previous?.fallbackDamage
        if let edit, let previous, previous.revision + 1 == document.revision {
            state.fallbackDamage = syntaxDamage.map(edit.translating)
        }
        states[document.id] = state

        guard LanguageRegistry.supports(document.language) else {
            if let previous, LanguageRegistry.supports(previous.language) { manager.remove(document.id) }
            return semanticDamage
        }

        let request = state.id
        manager.update(document, edit: edit, previousHighlightRevision: state.previousHighlightRevision) { [weak self] result in
            guard let self, var current = self.states[document.id], current.id == request else { return }
            switch result {
            case let .success(parsed):
                var damage = parsed.damage
                if let fallbackDamage = current.fallbackDamage { damage.append(fallbackDamage) }
                current.snapshot = parsed.snapshot
                current.fallbackDamage = nil
                self.states[document.id] = current
                onTreeSitter(damage)
            case let .failure(error):
                NSLog("LiteEdit syntax: %@", error.localizedDescription)
            }
        }
        return edit.flatMap { replacement in semanticDamage.map(replacement.translating) } ?? semanticDamage
    }

    package func invalidate(_ id: DocumentID) {
        states[id] = nil
        _ = semantics.remove(id)
        manager.remove(id)
    }

    private func snapshot(for document: Document) -> TreeSitterHighlightSnapshot? {
        guard let state = states[document.id], state.matches(document) else { return nil }
        return state.snapshot
    }

    package func stickyHeaders(for document: Document, at offset: Int) -> [StickyScopeHeader] {
        snapshot(for: document)?.stickyHeaders(at: offset) ?? []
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
            return batch(for: document, range: range, stage: .treeSitter, tokens: snapshot.tokens(in: range))
        }

        var tokens: [SyntaxTokenSpan] = []
        RegexSyntaxEngine.cached(for: document.language).enumerateLineTokens(in: document.content, range: range) {
            tokens.append($0)
        }
        if var state, LanguageRegistry.supports(document.language) {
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
                    self.batch(for: document, range: range, stage: .treeSitter, tokens: tokens)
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
