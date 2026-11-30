import CTreeSitter
import Foundation

/// A separate native tree handle, so the worker can edit its tree while the
/// editor is querying this revision. Access to this handle is serialized.
final class TreeSitterHighlightSnapshot: @unchecked Sendable {
    let tree: OpaquePointer
    private let grammar: TreeSitterGrammar
    private var queryCursor: OpaquePointer?
    let text: NSString
    let length: Int
    let lock = NSLock()
    var cachedFolds: [FoldRegion]?
    var cachedSymbols: [SyntaxDocumentSymbol]?
    var foldImportSymbols: Set<TSSymbol> { grammar.foldImportSymbols }

    init(tree: OpaquePointer, grammar: TreeSitterGrammar, content: String, length: Int) {
        self.tree = tree
        self.grammar = grammar
        self.text = content as NSString
        self.length = length
    }

    deinit {
        if let queryCursor { ts_query_cursor_delete(queryCursor) }
        ts_tree_delete(tree)
    }

    /// Returns whole captures that intersect the viewport, in paint order.
    func tokens(in range: NSRange) -> [SyntaxTokenSpan] {
        guard range.fits(in: length), range.length > 0 else { return [] }
        return lock.withLock { query(in: range) }
    }

    private func query(in range: NSRange) -> [SyntaxTokenSpan] {
        if queryCursor == nil { queryCursor = ts_query_cursor_new() }
        guard let queryCursor else { return [] }
        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(2048, range.length / 8))
        let rangeEnd = NSMaxRange(range)
        var hasInterpolation = false
        treeSitterMatches(in: range, tree: tree, query: grammar.query, using: queryCursor) { pattern, captures in
            let predicates = grammar.predicates[Int(pattern)]
            guard predicates.isEmpty || predicates.allSatisfy({ $0.matches(captures, in: text) }) else { return }
            for capture in captures {
                guard let style = grammar.captures[Int(capture.index)] else { continue }
                let captured = utf16Range(of: capture.node)
                guard captured.location < rangeEnd, NSMaxRange(captured) > range.location,
                      captured.length > 0 else { continue }
                if style.role == .plain { hasInterpolation = true }
                candidates.append(Candidate(span: SyntaxTokenSpan(range: captured, role: style.role),
                                            priority: style.priority, pattern: pattern))
            }
        }

        // The enclosing template is painted first, then its expression, then
        // the tokens inside that expression. Ordinary variables have lowest priority.
        if hasInterpolation {
            candidates.sort {
                let lhs = $0.span
                let rhs = $1.span
                return (lhs.range.location, -lhs.range.length, lhs.role == .plain ? 0 : 1)
                    < (rhs.range.location, -rhs.range.length, rhs.role == .plain ? 0 : 1)
            }
            var interpolations: [NSRange] = []
            for index in candidates.indices {
                let span = candidates[index].span
                while let parent = interpolations.last, NSMaxRange(parent) < NSMaxRange(span.range) {
                    interpolations.removeLast()
                }
                let sameRange = interpolations.last == span.range
                candidates[index].priority += (interpolations.count - (sameRange ? 1 : 0)) * 80
                if span.role == .plain, !sameRange {
                    interpolations.append(span.range)
                }
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.pattern != rhs.pattern { return lhs.pattern < rhs.pattern }
            return (lhs.span.range.location, lhs.span.range.length) < (rhs.span.range.location, rhs.span.range.length)
        }
        var previous: SyntaxTokenSpan?
        return candidates.compactMap { candidate in
            guard candidate.span != previous else { return nil }
            previous = candidate.span
            return candidate.span
        }
    }

    private struct Candidate {
        let span: SyntaxTokenSpan
        var priority: Int
        let pattern: UInt16
    }
}

/// Tree-sitter may report captures outside the byte range when the enclosing
/// query pattern overlaps it. The incremental invalidation pass uses those
/// captures to find dependent tokens on nearby lines.
func treeSitterMatches(
    in range: NSRange, tree: OpaquePointer, query: OpaquePointer, using existingCursor: OpaquePointer? = nil,
    _ visit: (UInt16, UnsafeBufferPointer<TSQueryCapture>) -> Void
) {
    guard let cursor = existingCursor ?? ts_query_cursor_new() else { return }
    defer { if existingCursor == nil { ts_query_cursor_delete(cursor) } }
    ts_query_cursor_set_byte_range(cursor, UInt32(range.location * 2), UInt32(NSMaxRange(range) * 2))
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree))
    var match = TSQueryMatch()
    while ts_query_cursor_next_match(cursor, &match) {
        visit(match.pattern_index, UnsafeBufferPointer(start: match.captures, count: Int(match.capture_count)))
    }
}
