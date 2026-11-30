import Foundation

public enum LineChangeKind: Equatable, Sendable {
    case added, modified, deleted
}

/// Inclusive, one-based current line numbers. A deletion is anchored at the
/// preceding surviving line (or line 1 for a deletion at the start).
public struct LineChangeMarker: Equatable, Sendable {
    public let line: Int
    public let endLine: Int
    public let kind: LineChangeKind

    public init(line: Int, endLine: Int, kind: LineChangeKind) {
        self.line = line
        self.endLine = endLine
        self.kind = kind
    }

    package static func appendChange(
        at start: Int, removed: Int, inserted: Int, to markers: inout [Self]
    ) {
        let modified = min(removed, inserted)
        if modified > 0 {
            markers.append(.init(line: start, endLine: start + modified - 1, kind: .modified))
        }
        if inserted > modified {
            markers.append(.init(line: start + modified, endLine: start + inserted - 1, kind: .added))
        } else if removed > modified {
            let anchor = max(1, start + inserted - 1)
            markers.append(.init(line: anchor, endLine: anchor, kind: .deleted))
        }
    }

    /// A saved-to-buffer delta for callers that want live changes. Bound the
    /// expensive edit script and coalesce an oversized changed middle.
    public static func liveChanges(from saved: String, to current: String) -> [Self] {
        let old = TextDiffLines.split(saved)
        let new = TextDiffLines.split(current)
        let shared = min(old.count, new.count)
        var prefix = 0
        while prefix < shared, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix, old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        let oldMiddle = old[prefix..<(old.count - suffix)]
        let newMiddle = new[prefix..<(new.count - suffix)]
        var markers: [Self] = []
        guard !oldMiddle.isEmpty, !newMiddle.isEmpty,
              oldMiddle.count <= 1_024, newMiddle.count <= 1_024 else {
            appendChange(at: prefix + 1, removed: oldMiddle.count, inserted: newMiddle.count, to: &markers)
            return markers
        }
        let delta = Array(newMiddle).difference(from: Array(oldMiddle))
        var removed = IndexSet()
        var inserted = IndexSet()
        for change in delta {
            switch change {
            case .insert(let offset, _, _): inserted.insert(offset)
            case .remove(let offset, _, _): removed.insert(offset)
            }
        }
        var i = 0
        var j = 0
        while i < oldMiddle.count || j < newMiddle.count {
            let oldStart = i
            let newStart = j
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            appendChange(at: prefix + newStart + 1, removed: i - oldStart, inserted: j - newStart, to: &markers)
            i += 1
            j += 1
        }
        return markers
    }

}

