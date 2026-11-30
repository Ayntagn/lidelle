import Foundation

package enum DiskComparison {
    private static let contextLines = 3

    nonisolated package static func diff(disk: String, local: String) async throws -> [FileDiff] {
        try Task.checkCancellation()
        let old = TextDiffLines.split(disk)
        let new = TextDiffLines.split(local)
        let changes = try changedRanges(from: old, to: new)
        guard !changes.isEmpty else { return [] }

        var hunks: [DiffHunk] = []
        var first = changes.startIndex
        for next in changes.indices.dropFirst()
            where changes[next].old.lowerBound - changes[next - 1].old.upperBound > 2 * contextLines {
            hunks.append(try makeHunk(for: changes[first..<next], old: old, new: new))
            first = next
        }
        hunks.append(try makeHunk(for: changes[first...], old: old, new: new))
        return [FileDiff(oldPath: "disk", newPath: "local", hunks: hunks)]
    }

    private struct Change {
        var old: Range<Int>
        var new: Range<Int>
    }

    private static func changedRanges(from old: [Data], to new: [Data]) throws -> [Change] {
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var oldEnd = old.count
        var newEnd = new.count
        while oldEnd > prefix, newEnd > prefix, old[oldEnd - 1] == new[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        let oldMiddle = old[prefix..<oldEnd]
        let newMiddle = new[prefix..<newEnd]
        if oldMiddle.isEmpty, newMiddle.isEmpty { return [] }
        if !oldMiddle.isEmpty, !newMiddle.isEmpty,
           let edits = try shortestEdits(from: oldMiddle, to: newMiddle) {
            return edits
        }
        // Keep the common ends and represent a very large changed middle as one replacement.
        return [Change(old: oldMiddle.indices, new: newMiddle.indices)]
    }

    /// Myers' shortest edit script, bounded by both its trace size and line comparisons.
    private static func shortestEdits(from old: ArraySlice<Data>, to new: ArraySlice<Data>) throws -> [Change]? {
        let limit = min(1_024, old.count + new.count)
        guard abs(old.count - new.count) <= limit else { return nil }
        let origin = limit + 1
        var frontier = [Int](repeating: 0, count: 2 * limit + 3)
        var trace: [[Int]] = []
        var comparisonsRemaining = 4_000_000
        for distance in 0...limit {
            try Task.checkCancellation()
            var row: [Int] = []
            for diagonal in stride(from: -distance, through: distance, by: 2) {
                let slot = origin + diagonal
                let insert = diagonal == -distance || (diagonal != distance && frontier[slot - 1] < frontier[slot + 1])
                var x = insert ? frontier[slot + 1] : frontier[slot - 1] + 1
                var y = x - diagonal
                while x < old.count, y < new.count {
                    comparisonsRemaining -= 1
                    guard comparisonsRemaining > 0 else { return nil }
                    if comparisonsRemaining.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    guard old[old.startIndex + x] == new[new.startIndex + y] else { break }
                    x += 1
                    y += 1
                }
                if x >= old.count, y >= new.count {
                    return recoverChanges(trace, old: old.indices, new: new.indices)
                }
                frontier[slot] = x
                row.append(x)
            }
            trace.append(row)
        }
        return nil
    }

    private static func recoverChanges(_ trace: [[Int]], old: Range<Int>, new: Range<Int>) -> [Change] {
        var x = old.count
        var y = new.count
        var changes: [Change] = []
        for depth in trace.indices.reversed() {
            let distance = depth + 1
            let diagonal = x - y
            let row = trace[depth]
            func previousX(on diagonal: Int) -> Int { row[(diagonal + depth) / 2] }
            let insert = diagonal == -distance ||
                (diagonal != distance && previousX(on: diagonal - 1) < previousX(on: diagonal + 1))
            let previousDiagonal = diagonal + (insert ? 1 : -1)
            x = previousX(on: previousDiagonal)
            y = x - previousDiagonal
            let oldIndex = old.lowerBound + x
            let newIndex = new.lowerBound + y
            let oldEnd = oldIndex + (insert ? 0 : 1)
            let newEnd = newIndex + (insert ? 1 : 0)
            if let last = changes.last, last.old.lowerBound == oldEnd, last.new.lowerBound == newEnd {
                changes[changes.count - 1] = Change(old: oldIndex..<last.old.upperBound,
                                                    new: newIndex..<last.new.upperBound)
            } else {
                changes.append(Change(old: oldIndex..<oldEnd, new: newIndex..<newEnd))
            }
        }
        return changes.reversed()
    }

    private static func makeHunk(for changes: ArraySlice<Change>, old: [Data], new: [Data]) throws -> DiffHunk {
        try Task.checkCancellation()
        let first = changes[changes.startIndex]
        let last = changes[changes.index(before: changes.endIndex)]
        let oldStart = max(0, first.old.lowerBound - contextLines)
        let newStart = max(0, first.new.lowerBound - contextLines)
        let oldEnd = min(old.count, last.old.upperBound + contextLines)
        let newEnd = min(new.count, last.new.upperBound + contextLines)
        var oldIndex = oldStart
        var newIndex = newStart
        var lines: [DiffLine] = []

        func append(_ kind: DiffLineKind, _ bytes: Data, oldLine: Int?, newLine: Int?) {
            let terminated = bytes.last == 0x0A
            var payload = terminated ? bytes.dropLast() : bytes
            if payload.last == 0x0D { payload = payload.dropLast() }
            lines.append(DiffLine(kind: kind, text: String(decoding: payload, as: UTF8.self),
                                  oldLineNumber: oldLine, newLineNumber: newLine))
            if !terminated {
                lines.append(DiffLine(kind: .noNewline, text: "No newline at end of file",
                                      oldLineNumber: nil, newLineNumber: nil))
            }
        }

        func appendContext(until end: Int) {
            while oldIndex < end {
                append(.context, old[oldIndex], oldLine: oldIndex + 1, newLine: newIndex + 1)
                oldIndex += 1
                newIndex += 1
            }
        }

        for change in changes {
            appendContext(until: change.old.lowerBound)
            for index in change.old {
                if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                append(.deletion, old[index], oldLine: index + 1, newLine: nil)
            }
            for index in change.new {
                if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                append(.addition, new[index], oldLine: nil, newLine: index + 1)
            }
            oldIndex = change.old.upperBound
            newIndex = change.new.upperBound
        }
        appendContext(until: oldEnd)
        return DiffHunk(oldStart: oldStart + (oldEnd == oldStart ? 0 : 1), oldCount: oldEnd - oldStart,
                        newStart: newStart + (newEnd == newStart ? 0 : 1), newCount: newEnd - newStart, lines: lines)
    }
}

enum TextDiffLines {
    static func split(_ text: String) -> [Data] {
        let bytes = text.utf8
        return bytes.split(omittingEmptySubsequences: false) { $0 == 0x0A }.compactMap { line in
            // Preserve the LF delimiter for equality and distinguish a trailing empty line from EOF.
            if line.endIndex == bytes.endIndex { return line.isEmpty ? nil : Data(line) }
            return Data(bytes[line.startIndex...line.endIndex])
        }
    }
}
