import CTreeSitter
import Foundation
import LiteEditCore

package struct StickyScopeHeader: Equatable, Sendable {
    package let line: Int
    package let utf16Offset: Int
    package let text: String
}

package struct BracketTokenSpan: Equatable, Sendable {
    package let range: NSRange
    package let depth: Int

    package init(range: NSRange, depth: Int) {
        self.range = range
        self.depth = depth
    }
}

package struct BracketPairMatch: Equatable, Sendable {
    package let opening: NSRange
    package let closing: NSRange

    package init(opening: NSRange, closing: NSRange) {
        self.opening = opening
        self.closing = closing
    }
}

extension TreeSitterHighlightSnapshot {
    private static let scopeTypes: Set<String> = [
        "function_declaration", "method_declaration", "func_literal", "type_declaration", "type_spec", "type_alias",
        "class_declaration", "abstract_class_declaration", "protocol_declaration", "init_declaration",
        "deinit_declaration", "function_item", "struct_item", "enum_item", "union_item", "trait_item",
        "impl_item", "type_item", "interface_declaration", "enum_declaration", "type_alias_declaration",
        "method_definition", "generator_function_declaration", "function_definition", "class_definition",
        "arrow_function", "function_expression",
    ]

    private static let literalTypes: Set<String> = [
        "string", "string_literal", "interpreted_string_literal", "raw_string_literal", "line_string_literal",
        "multi_line_string_literal", "regex", "regex_literal", "template_string", "concatenated_string",
        "character_literal", "char_literal", "rune_literal", "byte_literal",
    ]

    private static let delimiterCharacters = CharacterSet(charactersIn: "()[]{}")
    private static let siblingLimit: UInt32 = 256

    func stickyHeaders(at offset: Int) -> [StickyScopeHeader] {
        guard offset > 0, offset < length else { return [] }
        return lock.withLock {
            var cursor = ts_tree_cursor_new(ts_tree_root_node(tree))
            defer { ts_tree_cursor_delete(&cursor) }
            descend(&cursor, to: UInt32(offset * 2))
            var topLineStart: Int?
            var headers: [StickyScopeHeader] = []
            repeat {
                let node = ts_tree_cursor_current_node(&cursor)
                let type = String(cString: ts_node_type(node))
                if Self.isLiteral(type) { return [] }
                let start = Int(ts_node_start_byte(node)) / 2
                let row = Int(ts_node_start_point(node).row) + 1
                if Self.scopeTypes.contains(type) {
                    if topLineStart == nil {
                        var beginning = 0
                        text.getLineStart(&beginning, end: nil, contentsEnd: nil, for: NSRange(location: offset, length: 0))
                        topLineStart = beginning
                    }
                    guard let topLineStart, start < topLineStart else { continue }
                    var beginning = 0
                    var end = 0
                    text.getLineStart(&beginning, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
                    var labelEnd = min(start + 240, end)
                    if labelEnd < end, (0xDC00...0xDFFF).contains(text.character(at: labelEnd)) { labelEnd -= 1 }
                    var labelStart = max(beginning, start - 80)
                    if labelStart > beginning, (0xDC00...0xDFFF).contains(text.character(at: labelStart)) { labelStart -= 1 }
                    let prefix = NSRange(location: labelStart, length: labelEnd - labelStart)
                    let label = text.substring(with: prefix).trimmingCharacters(in: .whitespaces)
                    if headers.last?.line == row {
                        headers.removeLast()
                    }
                    if headers.count == 3 { headers.removeFirst() }
                    headers.append(.init(line: row, utf16Offset: start, text: label))
                }
            } while ts_tree_cursor_goto_parent(&cursor)
            return Array(headers.reversed())
        }
    }

    func enclosingDocumentSymbol(at offset: Int) -> DocumentSymbol? {
        guard offset >= 0, offset < length else { return nil }
        return lock.withLock {
            var cursor = ts_tree_cursor_new(ts_tree_root_node(tree))
            defer { ts_tree_cursor_delete(&cursor) }
            descend(&cursor, to: UInt32(offset * 2))
            repeat {
                let node = ts_tree_cursor_current_node(&cursor)
                let type = String(cString: ts_node_type(node))
                guard let symbol = Self.symbol(for: node, type: type) else { continue }
                let kind: Int
                switch symbol.kind {
                case .type: kind = 5
                case .function: kind = 12
                case .method: kind = 6
                case .namespace where type != "package_clause": kind = 3
                default: continue
                }
                guard let name = Self.nameNodes(for: node, field: symbol.field).first else { continue }
                return DocumentSymbol(name: text.substring(with: utf16Range(of: name)), detail: nil, kind: kind,
                                      range: Self.navigationRange(of: node), selectionRange: Self.navigationRange(of: name),
                                      children: nil)
            } while ts_tree_cursor_goto_parent(&cursor)
            return nil
        }
    }

    private static func navigationRange(of node: TSNode) -> NavigationRange {
        let start = ts_node_start_point(node)
        let end = ts_node_end_point(node)
        return NavigationRange(start: .init(line: Int(start.row), character: Int(start.column) / 2),
                               end: .init(line: Int(end.row), character: Int(end.column) / 2))
    }

    func bracketPair(at offset: Int) -> BracketPairMatch? {
        guard offset >= 0, offset <= length else { return nil }
        return lock.withLock {
            for candidate in [offset, offset - 1] where candidate >= 0 && candidate < length {
                guard Delimiter(text.character(at: candidate)) != nil else { continue }
                let byte = UInt32(candidate * 2)
                var cursor = ts_tree_cursor_new(ts_tree_root_node(tree))
                defer { ts_tree_cursor_delete(&cursor) }
                descend(&cursor, to: byte)
                let leaf = ts_tree_cursor_current_node(&cursor)
                guard ts_node_start_byte(leaf) == byte, delimiter(leaf) != nil, ts_tree_cursor_goto_parent(&cursor) else {
                    continue
                }
                let parent = ts_tree_cursor_current_node(&cursor)
                var isCode = true
                repeat {
                    if Self.isLiteral(String(cString: ts_node_type(ts_tree_cursor_current_node(&cursor)))) {
                        isCode = false
                        break
                    }
                } while ts_tree_cursor_goto_parent(&cursor)
                if isCode, let match = pair(containing: candidate, in: parent) { return match }
            }
            return nil
        }
    }

    func bracketTokens(in range: NSRange) -> [BracketTokenSpan] {
        guard range.fits(in: length), range.length > 0, range.length <= 12_000,
              text.rangeOfCharacter(from: Self.delimiterCharacters, options: .literal, range: range).location != NSNotFound else {
            return []
        }
        return lock.withLock {
            let start = UInt32(range.location * 2)
            let end = UInt32(NSMaxRange(range) * 2)
            var cursor = ts_tree_cursor_new(ts_tree_root_node(tree))
            defer { ts_tree_cursor_delete(&cursor) }
            var spans: [BracketTokenSpan] = []
            var frames: [[UInt16]] = [[]]
            var depth = 0
            var visited = 0
            while visited < 18_000 {
                let node = ts_tree_cursor_current_node(&cursor)
                let lower = ts_node_start_byte(node)
                if lower >= end { break }
                visited += 1
                if ts_node_end_byte(node) > start,
                   !ts_node_is_named(node) || !Self.isLiteral(String(cString: ts_node_type(node))) {
                    if let token = delimiter(node) {
                        let frame = frames.count - 1
                        depth -= frames[frame].count
                        if !token.opens { token.update(&frames[frame]) }
                        spans.append(.init(range: utf16Range(of: node), depth: depth + frames[frame].count))
                        if token.opens { token.update(&frames[frame]) }
                        depth += frames[frame].count
                    } else if lower < start {
                        if ts_tree_cursor_goto_first_child_for_byte(&cursor, start) >= 0 {
                            let opened = openings(in: node, before: start)
                            frames.append(opened)
                            depth += opened.count
                            continue
                        }
                    } else if ts_tree_cursor_goto_first_child(&cursor) {
                        frames.append([])
                        continue
                    }
                }
                while !ts_tree_cursor_goto_next_sibling(&cursor) {
                    guard ts_tree_cursor_goto_parent(&cursor) else { return spans }
                    depth -= frames.removeLast().count
                }
            }
            return spans
        }
    }

    private func descend(_ cursor: inout TSTreeCursor, to byte: UInt32) {
        while ts_tree_cursor_goto_first_child_for_byte(&cursor, byte) >= 0 {
            if ts_node_start_byte(ts_tree_cursor_current_node(&cursor)) > byte {
                _ = ts_tree_cursor_goto_parent(&cursor)
                break
            }
        }
    }

    private static func isLiteral(_ type: String) -> Bool {
        literalTypes.contains(type) || type.contains("comment")
    }

    private struct Delimiter {
        let kind: UInt16
        let opens: Bool

        init?(_ value: UInt16) {
            switch value {
            case 40, 91, 123: kind = value; opens = true
            case 41: kind = 40; opens = false
            case 93: kind = 91; opens = false
            case 125: kind = 123; opens = false
            default: return nil
            }
        }

        func update(_ stack: inout [UInt16]) {
            if opens { stack.append(kind) }
            else if stack.last == kind { stack.removeLast() }
            else { stack.removeAll(keepingCapacity: true) }
        }
    }

    private func delimiter(_ node: TSNode) -> Delimiter? {
        guard !ts_node_is_null(node), !ts_node_is_missing(node),
              ts_node_end_byte(node) == ts_node_start_byte(node) + 2 else { return nil }
        let type = ts_node_type(node)!
        guard type[1] == 0 else { return nil }
        return Delimiter(UInt16(UInt8(bitPattern: type[0])))
    }

    private func boundaryPair(_ node: TSNode) -> (BracketPairMatch, UInt16)? {
        var cursor = ts_tree_cursor_new(node)
        defer { ts_tree_cursor_delete(&cursor) }
        guard ts_tree_cursor_goto_first_child(&cursor) else { return nil }
        let first = ts_tree_cursor_current_node(&cursor)
        guard let opening = delimiter(first), opening.opens else { return nil }
        _ = ts_tree_cursor_goto_parent(&cursor)
        guard ts_tree_cursor_goto_last_child(&cursor) else { return nil }
        let last = ts_tree_cursor_current_node(&cursor)
        guard let closing = delimiter(last), !closing.opens, opening.kind == closing.kind else { return nil }
        return (.init(opening: utf16Range(of: first), closing: utf16Range(of: last)), opening.kind)
    }

    private func openings(in node: TSNode, before byte: UInt32) -> [UInt16] {
        if ts_node_child_count(node) > Self.siblingLimit {
            // Large blocks and lists put their enclosing delimiters at the edges.
            if let (pair, kind) = boundaryPair(node),
               pair.opening.location < Int(byte / 2), Int(byte / 2) <= pair.closing.location { return [kind] }
            return []
        }
        var cursor = ts_tree_cursor_new(node)
        defer { ts_tree_cursor_delete(&cursor) }
        guard ts_tree_cursor_goto_first_child(&cursor) else { return [] }
        var stack: [UInt16] = []
        repeat {
            let child = ts_tree_cursor_current_node(&cursor)
            if ts_node_start_byte(child) >= byte { break }
            delimiter(child)?.update(&stack)
        } while ts_tree_cursor_goto_next_sibling(&cursor)
        return stack
    }

    private func pair(containing offset: Int, in node: TSNode) -> BracketPairMatch? {
        if ts_node_child_count(node) > Self.siblingLimit {
            guard let (pair, _) = boundaryPair(node),
                  offset == pair.opening.location || offset == pair.closing.location else { return nil }
            return pair
        }
        var cursor = ts_tree_cursor_new(node)
        defer { ts_tree_cursor_delete(&cursor) }
        guard ts_tree_cursor_goto_first_child(&cursor) else { return nil }
        var stack: [(kind: UInt16, range: NSRange)] = []
        repeat {
            let child = ts_tree_cursor_current_node(&cursor)
            guard let token = delimiter(child) else { continue }
            let range = utf16Range(of: child)
            if token.opens {
                stack.append((token.kind, range))
            } else if stack.last?.kind == token.kind, let opening = stack.popLast() {
                if offset == opening.range.location || offset == range.location {
                    return .init(opening: opening.range, closing: range)
                }
            } else {
                stack.removeAll(keepingCapacity: true)
            }
        } while ts_tree_cursor_goto_next_sibling(&cursor)
        return nil
    }
}
