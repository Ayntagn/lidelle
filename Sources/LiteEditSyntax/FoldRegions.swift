import CTreeSitter
import Foundation

package enum FoldRegionKind: Hashable, Sendable {
    case function, method, type, comment, imports, indentation, heading
}

/// Lines are one-based and inclusive. Offsets span complete physical lines, with an exclusive end.
package struct FoldRegion: Hashable, Sendable {
    package let startLine: Int
    package let endLine: Int
    package let startUTF16: Int
    package let endUTF16: Int
    package let kind: FoldRegionKind

    package init(startLine: Int, endLine: Int, startUTF16: Int, endUTF16: Int, kind: FoldRegionKind) {
        self.startLine = startLine
        self.endLine = endLine
        self.startUTF16 = startUTF16
        self.endUTF16 = endUTF16
        self.kind = kind
    }

    fileprivate static func sorted(_ regions: [FoldRegion]) -> [FoldRegion] {
        regions.sorted { ($0.startLine, -$0.endLine) < ($1.startLine, -$1.endLine) }
    }
}

extension TreeSitterHighlightSnapshot {
    static let importTypes = [
        "import_declaration", "import_statement", "import_from_statement", "use_declaration",
    ]

    private static let methodTypes: Set<String> = [
        "method_declaration", "method_definition", "init_declaration", "deinit_declaration",
    ]

    private static let functionTypes: Set<String> = [
        "function_declaration", "function_definition", "function_item", "func_literal",
        "lambda_literal", "generator_function_declaration", "function_expression", "arrow_function",
    ]

    private static let typeDeclarations: Set<String> = [
        "type_declaration", "class_declaration", "class_definition", "abstract_class_declaration",
        "protocol_declaration", "interface_declaration", "enum_declaration", "type_alias_declaration",
        "struct_item", "enum_item", "union_item", "trait_item", "impl_item",
    ]

    func foldRegions() -> [FoldRegion] {
        if let ready = readyFoldRegions { return ready }
        // The fold walk may visit a large tree. Use a private cursor on a
        // retained copy so painting can query the same revision concurrently.
        guard let copy = lock.withLock({ ts_tree_copy(tree) }) else { return [] }
        defer { ts_tree_delete(copy) }
        let regions = computeFoldRegions(in: copy)
        if !Task.isCancelled { lock.withLock { cachedFolds = regions } }
        return regions
    }

    var readyFoldRegions: [FoldRegion]? {
        lock.withLock { cachedFolds }
    }

    private func computeFoldRegions(in copy: OpaquePointer) -> [FoldRegion] {
        var visited = 0
        var regions: [FoldRegion] = []
        var pendingImports: (node: TSNode, last: TSNode, level: UInt32)?
        func finishImportGroup() {
            if let pending = pendingImports, let fold = fold(first: pending.node, last: pending.last, kind: .imports) {
                regions.append(fold)
            }
            pendingImports = nil
        }

        var cursor = ts_tree_cursor_new(ts_tree_root_node(copy))
        defer { ts_tree_cursor_delete(&cursor) }
        while true {
            visited += 1
            if visited & 2047 == 0, Task.isCancelled { return [] }
            let node = ts_tree_cursor_current_node(&cursor)
            let start = ts_node_start_point(node)
            let end = ts_node_end_point(node)
            let isMultiline = end.row > start.row
            if ts_node_is_named(node) {
                if foldImportSymbols.contains(ts_node_symbol(node)) {
                    let level = ts_tree_cursor_current_depth(&cursor)
                    if let pending = pendingImports, pending.level == level,
                       start.row <= ts_node_end_point(pending.last).row + 1 {
                        pendingImports?.last = node
                    } else {
                        finishImportGroup()
                        pendingImports = (node, node, level)
                    }
                } else {
                    if let pending = pendingImports, ts_tree_cursor_current_depth(&cursor) <= pending.level {
                        finishImportGroup()
                    }
                    if isMultiline, let kind = foldKind(String(cString: ts_node_type(node)), node: node),
                       let fold = fold(first: node, last: node, kind: kind) {
                        regions.append(fold)
                    }
                }
            }

            // No descendant of a single-line node can produce a multiline fold.
            if isMultiline, ts_tree_cursor_goto_first_child(&cursor) { continue }
            while !ts_tree_cursor_goto_next_sibling(&cursor) {
                guard ts_tree_cursor_goto_parent(&cursor) else {
                    finishImportGroup()
                    return FoldRegion.sorted(regions)
                }
            }
        }
    }

    private func foldKind(_ type: String, node: TSNode) -> FoldRegionKind? {
        if Self.typeDeclarations.contains(type) { return .type }
        if Self.methodTypes.contains(type) { return .method }
        if Self.functionTypes.contains(type) {
            var parent = ts_node_parent(node)
            while !ts_node_is_null(parent) {
                let ancestor = String(cString: ts_node_type(parent))
                if Self.typeDeclarations.contains(ancestor) { return .method }
                if Self.functionTypes.contains(ancestor) { break }
                parent = ts_node_parent(parent)
            }
            return .function
        }
        if ["comment", "block_comment", "multiline_comment"].contains(type) { return .comment }
        return nil
    }

    private func fold(first: TSNode, last: TSNode, kind: FoldRegionKind) -> FoldRegion? {
        let startLine = Int(ts_node_start_point(first).row) + 1
        let end = ts_node_end_point(last)
        let endLine = Int(end.row) + (end.column == 0 ? 0 : 1)
        let firstOffset = Int(ts_node_start_byte(first)) / 2
        let lastOffset = Int(ts_node_end_byte(last)) / 2 - 1
        guard endLine > startLine, lastOffset >= firstOffset else { return nil }
        let startUTF16 = text.lineRange(for: NSRange(location: firstOffset, length: 0)).location
        let endUTF16 = NSMaxRange(text.lineRange(for: NSRange(location: lastOffset, length: 0)))
        return FoldRegion(startLine: startLine, endLine: endLine, startUTF16: startUTF16,
                          endUTF16: endUTF16, kind: kind)
    }

    func selectionAncestors(containing range: NSRange) -> [NSRange] {
        guard range.fits(in: length), length > 0 else { return [] }
        return lock.withLock {
            let start = UInt32(range.location * 2)
            let end = UInt32(NSMaxRange(range) * 2)
            let root = ts_tree_root_node(tree)
            var node = ts_node_named_descendant_for_byte_range(root, start, end)
            var result: [NSRange] = []
            while !ts_node_is_null(node) {
                let span = utf16Range(of: node)
                if span.length > (result.last?.length ?? range.length),
                   span.location <= range.location, NSMaxRange(span) >= NSMaxRange(range) {
                    result.append(span)
                }
                node = ts_node_parent(node)
            }
            return result
        }
    }
}

enum FallbackFolds {
    static func indentation(_ text: NSString, tabWidth: Int) -> [FoldRegion] {
        struct Line {
            let number: Int
            let start: Int
            let end: Int
            let indent: Int
        }

        let tabWidth = max(1, tabWidth)
        var stack: [Line] = []
        var previous: Line?
        var regions: [FoldRegion] = []
        func close(_ header: Line, at last: Line) {
            regions.append(FoldRegion(startLine: header.number, endLine: last.number,
                                      startUTF16: header.start, endUTF16: last.end, kind: .indentation))
        }

        scanLines(text) { number, start, contentEnd, next in
            var firstContent = start
            var indent = 0
            while firstContent < contentEnd {
                let character = text.character(at: firstContent)
                if character == 32 { indent += 1 }
                else if character == 9 { indent += tabWidth - indent % tabWidth }
                else { break }
                firstContent += 1
            }
            guard firstContent < contentEnd else { return }
            if let previous {
                while let header = stack.last, header.indent >= indent {
                    close(stack.removeLast(), at: previous)
                }
                if indent > previous.indent { stack.append(previous) }
            }
            previous = Line(number: number, start: start, end: next, indent: indent)
        }
        if let previous {
            for header in stack { close(header, at: previous) }
        }
        return FoldRegion.sorted(regions)
    }

    static func markdown(_ text: NSString) -> [FoldRegion] {
        struct Line {
            let number: Int
            let start: Int
            let end: Int
        }

        var stack: [(level: Int, header: Line, through: Int)] = []
        var previous: Line?
        var titleCandidate: (line: Line, before: Line?)?
        var fence: (character: UInt16, count: Int)?
        var regions: [FoldRegion] = []
        func addHeading(_ header: Line, through line: Int, level: Int, before: Line?) {
            while let current = stack.last, current.level >= level {
                stack.removeLast()
                finish(current, at: before)
            }
            stack.append((level, header, line))
        }
        func finish(_ heading: (level: Int, header: Line, through: Int), at last: Line?) {
            guard let last, last.number > heading.through else { return }
            regions.append(FoldRegion(startLine: heading.header.number, endLine: last.number,
                                      startUTF16: heading.header.start, endUTF16: last.end, kind: .heading))
        }

        scanLines(text) { number, start, contentEnd, next in
            var marker = start
            while marker < contentEnd, text.character(at: marker) == 32 || text.character(at: marker) == 9 {
                marker += 1
            }
            guard marker < contentEnd else { titleCandidate = nil; return }

            let current = Line(number: number, start: start, end: next)
            let character = text.character(at: marker)
            var run = marker
            while run < contentEnd, text.character(at: run) == character { run += 1 }
            let count = run - marker
            let tailIsBlank = (run..<contentEnd).allSatisfy {
                text.character(at: $0) == 32 || text.character(at: $0) == 9
            }
            let canMark = marker - start <= 3
                && (start..<marker).allSatisfy { text.character(at: $0) == 32 }

            if let open = fence {
                if canMark, character == open.character, count >= open.count, tailIsBlank { fence = nil }
                titleCandidate = nil
            } else if canMark, character == 96 || character == 126, count >= 3 {
                fence = (character, count)
                titleCandidate = nil
            } else if canMark, character == 35, count <= 6,
                      run == contentEnd || text.character(at: run) == 32 || text.character(at: run) == 9 {
                addHeading(current, through: number, level: count, before: previous)
                titleCandidate = nil
            } else if canMark, character == 61 || character == 45, tailIsBlank, let title = titleCandidate {
                addHeading(title.line, through: number, level: character == 61 ? 1 : 2, before: title.before)
                titleCandidate = nil
            } else {
                titleCandidate = canMark && !(character == 45 && tailIsBlank) ? (current, previous) : nil
            }
            previous = current
        }
        for heading in stack { finish(heading, at: previous) }
        return FoldRegion.sorted(regions)
    }

    private static func scanLines(_ text: NSString, _ visit: (Int, Int, Int, Int) -> Void) {
        var line = 1
        var start = 0
        while start < text.length {
            if line & 1023 == 0, Task.isCancelled { break }
            var end = 0
            var contentEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start, length: 0))
            visit(line, start, contentEnd, end)
            start = end
            line += 1
        }
    }
}
