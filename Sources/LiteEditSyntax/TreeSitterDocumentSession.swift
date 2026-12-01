import CTreeSitter
import Foundation
import LiteEditCore

/// Owns the mutable parser, tree and input buffer on the syntax worker.
final class TreeSitterDocumentSession {
    let language: DocumentLanguage
    let usesTSX: Bool
    private(set) var revision: Int
    private let grammar: TreeSitterGrammar
    private let parser: OpaquePointer
    private var tree: OpaquePointer
    private var buffer: UTF16Buffer
    // Snapshots share this immutable bridge instead of converting the full
    // Swift String on every snapshot of the same revision.
    private var content: NSString

    init(language: DocumentLanguage, content: String, revision: Int, registry: LanguageRegistry, usesTSX: Bool = false,
         cancellation: SyntaxCancellation? = nil) throws {
        try cancellation?.check()
        guard let grammar = try registry.grammar(for: language, usesTSX: usesTSX) else {
            throw TreeSitterError.unsupportedLanguage(language)
        }
        let buffer = try UTF16Buffer(content, cancellation: cancellation)
        guard let parser = ts_parser_new() else { throw TreeSitterError.parserUnavailable }
        guard ts_parser_set_language(parser, grammar.language) else {
            ts_parser_delete(parser)
            throw TreeSitterError.parserUnavailable
        }
        guard let tree = buffer.parse(using: parser, oldTree: nil, cancellation: cancellation) else {
            ts_parser_delete(parser)
            try cancellation?.check()
            throw TreeSitterError.parseFailed
        }
        self.language = language
        self.usesTSX = usesTSX
        self.grammar = grammar
        self.parser = parser
        self.tree = tree
        self.buffer = buffer
        self.content = content as NSString
        self.revision = revision
    }

    deinit {
        ts_tree_delete(tree)
        ts_parser_delete(parser)
    }

    /// Includes the replacement itself even if the tree shape stayed the same.
    func applyEdit(_ edit: SyntaxEdit, content: String, revision: Int, baseRevision: Int? = nil,
                   cancellation: SyntaxCancellation? = nil) throws -> [NSRange] {
        try cancellation?.check()
        let updated = content as NSString
        guard (baseRevision ?? revision - 1) == self.revision, revision > self.revision,
              edit.oldRange.location == edit.newRange.location,
              edit.oldRange.fits(in: buffer.count), edit.newRange.fits(in: updated.length),
              updated.length - buffer.count == edit.delta else { throw TreeSitterError.invalidEdit }
        guard updated.length <= Int(UInt32.max / 2) else { throw TreeSitterError.inputTooLarge }

        let replacement = Array(updated.substring(with: edit.newRange).utf16)
        guard replacement.count == edit.newRange.length else { throw TreeSitterError.invalidEdit }
        let oldUnits = Array(buffer.units[edit.oldRange.location..<NSMaxRange(edit.oldRange)])
        let inputEdit = buffer.replace(edit.oldRange, with: replacement, points: edit.points)

        let editedTree = ts_tree_copy(tree)!
        defer { ts_tree_delete(editedTree) }
        var coordinates = inputEdit
        ts_tree_edit(editedTree, &coordinates)
        guard let newTree = buffer.parse(using: parser, oldTree: editedTree, cancellation: cancellation) else {
            _ = buffer.replace(edit.newRange, with: oldUnits)
            ts_parser_reset(parser)
            try cancellation?.check()
            throw TreeSitterError.parseFailed
        }

        var count: UInt32 = 0
        let changed = ts_tree_get_changed_ranges(editedTree, newTree, &count)
        defer { free(changed) }
        let ranges = UnsafeBufferPointer(start: changed, count: Int(count)).map { range in
            NSRange(location: Int(range.start_byte) / 2, length: Int(range.end_byte - range.start_byte) / 2)
        }
        let editedRanges = [edit.newRange] + ranges
        let inverse = SyntaxEdit(oldRange: edit.newRange, newRange: edit.oldRange)
        let oldDependencies = dependentCaptures(in: tree, length: buffer.count - edit.delta,
                                                touching: [edit.oldRange] + ranges.map(inverse.translating))
        let newDependencies = dependentCaptures(in: newTree, length: buffer.count, touching: editedRanges)
        ts_tree_delete(tree)
        tree = newTree
        self.content = updated
        self.revision = revision
        return editedRanges + oldDependencies.map(edit.translating) + newDependencies
    }

    func snapshot() -> TreeSitterHighlightSnapshot {
        TreeSitterHighlightSnapshot(tree: ts_tree_copy(tree)!, grammar: grammar, content: content, length: buffer.count)
    }

    var estimatedRetainedBytes: Int {
        // The O(1) visible-node count proxies for heap subtrees, which also
        // include child links, hidden grammar rules, and allocator overhead.
        let nodes = Int(ts_node_descendant_count(ts_tree_root_node(tree)))
        return nodes * 96 + buffer.retainedBytes + content.length * MemoryLayout<UInt16>.stride
    }

    private func dependentCaptures(in tree: OpaquePointer, length: Int, touching ranges: [NSRange]) -> [NSRange] {
        guard length > 0 else { return [] }
        var dependencies: [NSRange] = []
        for range in ranges {
            // A capture beyond a changed range must come from a pattern that
            // crosses one of its boundaries. Only query those boundaries.
            let start = min(range.location, length - 1)
            let end = max(0, min(NSMaxRange(range) - 1, length - 1))
            let boundaries = start == end ? [start] : [start, end]
            for offset in boundaries {
                treeSitterMatches(in: NSRange(location: offset, length: 1), tree: tree, query: grammar.query) { _, captures in
                    for capture in captures where grammar.captures[Int(capture.index)] != nil {
                        let candidate = utf16Range(of: capture.node)
                        if candidate.length > 0,
                           candidate.location < range.location || NSMaxRange(candidate) > NSMaxRange(range) {
                            dependencies.append(candidate)
                        }
                    }
                }
            }
        }
        return dependencies
    }
}

private struct UTF16Buffer {
    private(set) var units: [UInt16]
    // Tree-sitter rows advance on LF only. CR contributes one UTF-16 unit to
    // the byte column, including the CR in CRLF.
    private var lineStarts: [Int]
    var count: Int { units.count }
    var retainedBytes: Int {
        units.capacity * MemoryLayout<UInt16>.stride + lineStarts.capacity * MemoryLayout<Int>.stride
    }

    init(_ text: String, cancellation: SyntaxCancellation?) throws {
        try cancellation?.check()
        let length = text.utf16.count
        guard length <= Int(UInt32.max / 2) else { throw TreeSitterError.inputTooLarge }
        units = Array(text.utf16)
        lineStarts = [0]
        for (index, unit) in units.enumerated() {
            if index.isMultiple(of: 4_096) { try cancellation?.check() }
            if unit == 0x0A { lineStarts.append(index + 1) }
        }
    }

    mutating func replace(_ range: NSRange, with replacement: [UInt16], points: SyntaxEdit.Points? = nil) -> TSInputEdit {
        let start = range.location
        let oldEnd = NSMaxRange(range)
        let newEnd = start + replacement.count
        let first = upperBound(start)
        let last = upperBound(oldEnd)
        let startPoint = point(at: start, row: first - 1, supplied: points?.start)
        let oldEndPoint = point(at: oldEnd, row: last - 1, supplied: points?.oldEnd)

        var newStarts: [Int] = []
        for (index, unit) in replacement.enumerated() where unit == 0x0A {
            newStarts.append(start + index + 1)
        }
        let newLineStart = newStarts.last ?? lineStarts[first - 1]
        let newEndPoint = Self.point(row: first - 1 + newStarts.count, column: newEnd - newLineStart,
                                      supplied: points?.newEnd)
        let delta = replacement.count - range.length
        if delta != 0 {
            for index in last..<lineStarts.count { lineStarts[index] += delta }
        }
        lineStarts.replaceSubrange(first..<last, with: newStarts)
        units.replaceSubrange(start..<oldEnd, with: replacement)
        return TSInputEdit(start_byte: UInt32(start * 2), old_end_byte: UInt32(oldEnd * 2),
                           new_end_byte: UInt32(newEnd * 2), start_point: startPoint,
                           old_end_point: oldEndPoint, new_end_point: newEndPoint)
    }

    private func upperBound(_ offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count
        while low < high {
            let middle = low + (high - low) / 2
            if lineStarts[middle] <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func point(at offset: Int, row: Int, supplied: TextPosition?) -> TSPoint {
        Self.point(row: row, column: offset - lineStarts[row], supplied: supplied)
    }

    private static func point(row: Int, column: Int, supplied: TextPosition?) -> TSPoint {
        if let supplied, supplied.line == row, supplied.utf16Column == column {
            return TSPoint(row: UInt32(supplied.line), column: UInt32(supplied.utf16Column * 2))
        }
        return TSPoint(row: UInt32(row), column: UInt32(column * 2))
    }

    func parse(using parser: OpaquePointer, oldTree: OpaquePointer?, cancellation: SyntaxCancellation?) -> OpaquePointer? {
        guard cancellation?.isCancelled != true else { return nil }
        return units.withUnsafeBytes { buffer in
            withUnsafePointer(to: buffer) { payload in
                let input = TSInput(
                    payload: UnsafeMutableRawPointer(mutating: payload),
                    read: { payload, offset, _, bytesRead in
                        let buffer = payload!.assumingMemoryBound(to: UnsafeRawBufferPointer.self).pointee
                        guard Int(offset) < buffer.count else {
                            bytesRead!.pointee = 0
                            return nil
                        }
                        bytesRead!.pointee = UInt32(buffer.count - Int(offset))
                        return buffer.baseAddress!.advanced(by: Int(offset)).assumingMemoryBound(to: CChar.self)
                    },
                    encoding: TSInputEncodingUTF16LE,
                    decode: nil
                )
                guard let cancellation else { return ts_parser_parse(parser, oldTree, input) }
                return withExtendedLifetime(cancellation) {
                    let options = TSParseOptions(
                        payload: Unmanaged.passUnretained(cancellation).toOpaque(),
                        progress_callback: { state in
                            guard let payload = state?.pointee.payload else { return false }
                            return Unmanaged<SyntaxCancellation>.fromOpaque(payload).takeUnretainedValue().isCancelled
                        }
                    )
                    return ts_parser_parse_with_options(parser, oldTree, input, options)
                }
            }
        }
    }
}
