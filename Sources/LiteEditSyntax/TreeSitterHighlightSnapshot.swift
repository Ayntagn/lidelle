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
    var cachedSymbolNameBytes = 0
    var foldImportSymbols: Set<TSSymbol> { grammar.foldImportSymbols }

    init(tree: OpaquePointer, grammar: TreeSitterGrammar, content: NSString, length: Int) {
        self.tree = tree
        self.grammar = grammar
        self.text = content
        self.length = length
    }

    deinit {
        if let queryCursor { ts_query_cursor_delete(queryCursor) }
        ts_tree_delete(tree)
    }

    var summaryRetainedBytes: Int {
        lock.withLock {
            (cachedFolds?.capacity ?? 0) * MemoryLayout<FoldRegion>.stride
                + (cachedSymbols?.capacity ?? 0) * MemoryLayout<SyntaxDocumentSymbol>.stride
                + cachedSymbolNameBytes
        }
    }

    /// Returns whole captures that intersect the viewport, in paint order.
    func tokens(in range: NSRange) -> [SyntaxTokenSpan] {
        guard range.fits(in: length), range.length > 0 else { return [] }
        return lock.withLock { query(in: range) }
    }

    private func query(in range: NSRange) -> [SyntaxTokenSpan] {
        if queryCursor == nil { queryCursor = ts_query_cursor_new() }
        guard let queryCursor else { return [] }
        if let order = grammar.paintOrder { return groupedTokens(in: range, cursor: queryCursor, order: order) }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(2048, range.length / 8))
        var hasInterpolation = false
        forEachCapture(in: range, cursor: queryCursor) { pattern, _, style, captured in
            if style.role == .plain { hasInterpolation = true }
            candidates.append(Candidate(range: captured, style: style, pattern: pattern))
        }

        // The enclosing template is painted first, then its expression, then
        // the tokens inside that expression. Ordinary variables have lowest priority.
        if hasInterpolation {
            candidates.sort {
                ($0.start, -$0.length, $0.role == .plain ? 0 : 1) < ($1.start, -$1.length, $1.role == .plain ? 0 : 1)
            }
            var interpolations: [NSRange] = []
            for index in candidates.indices {
                let candidate = candidates[index]
                let range = NSRange(location: candidate.start, length: candidate.length)
                while let parent = interpolations.last, NSMaxRange(parent) < NSMaxRange(range) {
                    interpolations.removeLast()
                }
                let sameRange = interpolations.last == range
                candidates[index].priority += (interpolations.count - (sameRange ? 1 : 0)) * 80
                if candidate.role == .plain, !sameRange {
                    interpolations.append(range)
                }
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.pattern != rhs.pattern { return lhs.pattern < rhs.pattern }
            return lhs.coordinates < rhs.coordinates
        }
        var spans: [SyntaxTokenSpan] = []
        spans.reserveCapacity(candidates.count)
        for candidate in candidates {
            let span = SyntaxTokenSpan(range: NSRange(location: candidate.start, length: candidate.length), role: candidate.role)
            if spans.last != span { spans.append(span) }
        }
        return spans
    }

    private func forEachCapture(in range: NSRange, cursor: OpaquePointer,
                                _ visit: (UInt16, Int, TreeSitterCapture, NSRange) -> Void) {
        let rangeEnd = NSMaxRange(range)
        let styles = grammar.captures
        let queryPredicates = grammar.predicates
        treeSitterMatches(in: range, tree: tree, query: grammar.query, using: cursor) { pattern, captures in
            let predicates = queryPredicates[Int(pattern)]
            guard predicates.isEmpty || predicates.allSatisfy({ $0.matches(captures, in: text) }) else { return }
            for capture in captures {
                let index = Int(capture.index)
                guard let style = styles[index] else { continue }
                let captured = utf16Range(of: capture.node)
                guard captured.location < rangeEnd, NSMaxRange(captured) > range.location,
                      captured.length > 0 else { continue }
                visit(pattern, index, style, captured)
            }
        }
    }

    private func groupedTokens(in range: NSRange, cursor: OpaquePointer, order: TreeSitterPaintOrder) -> [SyntaxTokenSpan] {
        var groups = Array(repeating: PaintGroup(), count: order.groupCount)
        let styleCount = grammar.captures.count
        var count = 0
        forEachCapture(in: range, cursor: cursor) { pattern, index, style, captured in
            let rank = order.ranks[Int(pattern) * styleCount + index]
            groups[rank].append(SyntaxTokenSpan(range: captured, role: style.role))
            count += 1
        }
        var spans: [SyntaxTokenSpan] = []
        spans.reserveCapacity(count)
        for index in groups.indices {
            if groups[index].needsSort { groups[index].spans.sort(by: PaintGroup.precedes) }
            for span in groups[index].spans where spans.last != span { spans.append(span) }
        }
        return spans
    }

    private struct PaintGroup {
        var spans: [SyntaxTokenSpan] = []
        var needsSort = false

        mutating func append(_ span: SyntaxTokenSpan) {
            if !needsSort, let last = spans.last, Self.precedes(span, last) { needsSort = true }
            spans.append(span)
        }

        static func precedes(_ lhs: SyntaxTokenSpan, _ rhs: SyntaxTokenSpan) -> Bool {
            (lhs.range.location, lhs.range.length) < (rhs.range.location, rhs.range.length)
        }
    }

    private struct Candidate {
        // Tree-sitter addresses input with UInt32 byte offsets. Pack the UTF-16
        // coordinates in sort order to keep candidates small.
        let coordinates: UInt64
        var priority: Int
        let pattern: UInt16
        let role: SyntaxTokenRole

        var start: Int { Int(coordinates >> 32) }
        var length: Int { Int(UInt32(truncatingIfNeeded: coordinates)) }

        init(range: NSRange, style: TreeSitterCapture, pattern: UInt16) {
            coordinates = (UInt64(range.location) << 32) | UInt64(range.length)
            priority = style.priority
            role = style.role
            self.pattern = pattern
        }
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
