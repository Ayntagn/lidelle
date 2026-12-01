import Foundation
import LiteEditCore

package struct SemanticTokenSpan: Equatable, Sendable {
    package let range: NSRange
    package let role: SyntaxTokenRole

    package init(range: NSRange, role: SyntaxTokenRole) {
        self.range = range
        self.role = role
    }
}

@MainActor
final class SemanticHighlightStore {
    private struct Entry {
        let tokens: [SemanticTokenSpan]
        let prefixEnd: [Int]

        init(_ tokens: [SemanticTokenSpan]) {
            self.tokens = tokens
            var end = 0
            prefixEnd = tokens.map {
                end = max(end, NSMaxRange($0.range))
                return end
            }
        }

        var bounds: NSRange? {
            guard let start = tokens.first?.range.location, let end = prefixEnd.last else { return nil }
            return NSRange(location: start, length: end - start)
        }
    }

    private var entries: [DocumentID: Entry] = [:]

    func replace(_ spans: [SemanticTokenSpan], id: DocumentID, length: Int) -> NSRange? {
        let sorted = spans.filter { $0.range.length > 0 && $0.range.fits(in: length) }
            .sorted { $0.range.location < $1.range.location }
        let previous = remove(id)
        guard !sorted.isEmpty else { return previous }
        let entry = Entry(sorted)
        entries[id] = entry
        return union(previous, entry.bounds)
    }

    func remove(_ id: DocumentID) -> NSRange? {
        entries.removeValue(forKey: id)?.bounds
    }

    func retainedBytes(for id: DocumentID) -> Int {
        guard let entry = entries[id] else { return 0 }
        return entry.tokens.capacity * MemoryLayout<SemanticTokenSpan>.stride
            + entry.prefixEnd.capacity * MemoryLayout<Int>.stride
    }

    func tokens(for id: DocumentID, in range: NSRange) -> [SemanticTokenSpan] {
        guard let entry = entries[id], range.length > 0 else { return [] }
        var low = 0
        var high = entry.tokens.count
        while low < high {
            let middle = low + (high - low) / 2
            if entry.prefixEnd[middle] <= range.location { low = middle + 1 } else { high = middle }
        }
        return entry.tokens[low...].prefix { $0.range.location < NSMaxRange(range) }
            .filter { NSMaxRange($0.range) > range.location }
    }
}

func union(_ lhs: NSRange?, _ rhs: NSRange?) -> NSRange? {
    guard let lhs else { return rhs }
    guard let rhs else { return lhs }
    return NSUnionRange(lhs, rhs)
}
