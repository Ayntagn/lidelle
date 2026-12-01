import CTreeSitter
import Foundation
import LiteEditCore

package struct SyntaxDocumentSymbol: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case type, function, method, property, variable, constant, namespace, heading, section
    }

    package let name: String
    package let kind: Kind
    package let range: NSRange
    package let line: Int
}

extension TreeSitterHighlightSnapshot {
    func documentSymbols(cancellation: SyntaxCancellation? = nil) -> [SyntaxDocumentSymbol] {
        if let ready = lock.withLock({ cachedSymbols }) { return ready }
        guard let copy = lock.withLock({ ts_tree_copy(tree) }) else { return [] }
        defer { ts_tree_delete(copy) }

        var cursor = ts_tree_cursor_new(ts_tree_root_node(copy))
        defer { ts_tree_cursor_delete(&cursor) }
        var result: [SyntaxDocumentSymbol] = []
        var nameBytes = 0
        var visited = 0
        while true {
            visited += 1
            if visited & 2047 == 0, Task.isCancelled || cancellation?.isCancelled == true { return [] }
            let node = ts_tree_cursor_current_node(&cursor)
            let kind = Self.nodeType(node)
            if let entry = Self.symbol(for: node, type: kind) {
                for nameNode in Self.nameNodes(for: node, field: entry.field) {
                    let range = utf16Range(of: nameNode)
                    guard range.length > 0, range.fits(in: length) else { continue }
                    let name = text.substring(with: range)
                    nameBytes += name.utf8.count
                    result.append(.init(name: name, kind: entry.kind, range: range,
                                        line: Int(ts_node_start_point(nameNode).row) + 1))
                }
            }
            if Self.canContainDeclarations(kind), ts_tree_cursor_goto_first_child(&cursor) { continue }
            while !ts_tree_cursor_goto_next_sibling(&cursor) {
                guard ts_tree_cursor_goto_parent(&cursor) else {
                    if !Task.isCancelled, cancellation?.isCancelled != true {
                        lock.withLock {
                            cachedSymbols = result
                            cachedSymbolNameBytes = nameBytes
                        }
                    }
                    return result
                }
            }
        }
    }

    func hoverDeclarations(for reference: LocalSymbolHoverResolver.Reference, at url: URL?, language: DocumentLanguage,
                           near offset: Int?, cancellation: SyntaxCancellation? = nil) -> [LocalSymbolHoverResolver.Declaration] {
        let symbols = documentSymbols(cancellation: cancellation)
        guard !Task.isCancelled, cancellation?.isCancelled != true,
              let copy = lock.withLock({ ts_tree_copy(tree) }) else { return [] }
        defer { ts_tree_delete(copy) }
        var matches: [(rank: Int, distance: Int, declaration: LocalSymbolHoverResolver.Declaration)] = []
        for (index, symbol) in symbols.enumerated() {
            if index.isMultiple(of: 512), Task.isCancelled || cancellation?.isCancelled == true { break }
            guard symbol.name == reference.name, symbol.kind != .heading, symbol.kind != .section else { continue }
            let root = ts_tree_root_node(copy)
            var node = ts_node_named_descendant_for_byte_range(root, UInt32(symbol.range.location * 2),
                                                               UInt32(NSMaxRange(symbol.range) * 2))
            while !ts_node_is_null(node) {
                if let entry = Self.symbol(for: node, type: Self.nodeType(node)), entry.kind == symbol.kind,
                   Self.nameNodes(for: node, field: entry.field).contains(where: { utf16Range(of: $0) == symbol.range }) {
                    break
                }
                node = ts_node_parent(node)
            }
            guard !ts_node_is_null(node), let signature = hoverSignature(for: node, symbol: symbol) else { continue }
            let rank: Int
            if let offset, NSLocationInRange(offset, symbol.range) {
                rank = 0
            } else if let qualifier = reference.qualifier, hoverQualifier(qualifier, matches: node, signature: signature.text) {
                rank = 1
            } else {
                rank = 2
            }
            let distance = offset.map { abs(symbol.range.location - $0) } ?? symbol.range.location
            let lineStart = text.lineRange(for: NSRange(location: symbol.range.location, length: 0)).location
            let column = symbol.range.location - lineStart
            let navigation = NavigationRange(start: .init(line: symbol.line - 1, character: column),
                                             end: .init(line: symbol.line - 1, character: column + symbol.range.length))
            let declaration = LocalSymbolHoverResolver.Declaration(
                name: symbol.name, kind: symbol.kind, signature: signature.text,
                documentation: leadingHoverComment(before: signature.start) ?? pythonDocstring(in: signature.body, language: language),
                url: url, range: symbol.range, line: symbol.line, navigationRange: navigation)
            matches.append((rank, distance, declaration))
            matches.sort { ($0.rank, $0.distance) < ($1.rank, $1.distance) }
            if matches.count > 8 { matches.removeLast() }
        }
        return matches.map(\.declaration)
    }

    private func hoverSignature(for node: TSNode, symbol: SyntaxDocumentSymbol) -> (text: String, start: Int, body: TSNode)? {
        let type = Self.nodeType(node)
        let parent = ts_node_parent(node)
        let parentType = Self.nodeType(parent)
        var start = Int(ts_node_start_byte(node)) / 2
        if parentType == "export_statement" || parentType == "lexical_declaration" || parentType == "variable_declaration" {
            start = Int(ts_node_start_byte(parent)) / 2
        } else if parentType == "type_declaration" {
            let outer = Int(ts_node_start_byte(parent)) / 2
            if start - outer <= 20, !text.substring(with: NSRange(location: outer, length: start - outer)).contains("(") {
                start = outer
            }
        }
        var body = Self.field("body", of: node)
        if type == "type_spec" {
            let value = Self.field("type", of: node)
            if ["struct_type", "interface_type"].contains(Self.nodeType(value)) {
                let range = utf16Range(of: value)
                let brace = text.range(of: "{", options: .literal, range: range)
                if brace.location != NSNotFound {
                    return hoverSignatureText(from: start, to: brace.location).map { ($0, start, body) }
                }
            }
        }
        if ts_node_is_null(body) {
            let value = Self.field("value", of: node)
            body = Self.field("body", of: value)
        }
        if ts_node_is_null(body) {
            for index in 0..<ts_node_named_child_count(node) {
                let child = ts_node_named_child(node, index)
                if ["function_body", "class_body", "enum_class_body", "protocol_body", "interface_body",
                    "field_declaration_list", "enum_variant_list", "declaration_list"].contains(Self.nodeType(child)) {
                    body = child
                    break
                }
            }
        }
        let end = ts_node_is_null(body) ? Int(ts_node_end_byte(node)) / 2 : Int(ts_node_start_byte(body)) / 2
        guard end >= NSMaxRange(symbol.range), let signature = hoverSignatureText(from: start, to: end) else { return nil }
        return (signature, start, body)
    }

    private func hoverSignatureText(from start: Int, to end: Int) -> String? {
        guard end > start else { return nil }
        var limit = start
        for _ in 0..<6 where limit < end {
            limit = NSMaxRange(text.lineRange(for: NSRange(location: limit, length: 0)))
        }
        limit = min(limit, start + 1_200, end)
        if limit < length, (0xDC00...0xDFFF).contains(text.character(at: limit)) { limit -= 1 }
        let signature = text.substring(with: NSRange(location: start, length: limit - start))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !signature.isEmpty else { return nil }
        return limit < end ? signature + "…" : signature
    }

    private func hoverQualifier(_ qualifier: String, matches node: TSNode, signature: String) -> Bool {
        if Self.nodeType(node) == "method_declaration", signature.hasPrefix("func ("),
           let close = signature.firstIndex(of: ")"),
           signature[..<close].split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).contains(Substring(qualifier)) {
            return true
        }
        var parent = ts_node_parent(node)
        while !ts_node_is_null(parent) {
            let name = Self.field("name", of: parent)
            if !ts_node_is_null(name), text.substring(with: utf16Range(of: name)) == qualifier { return true }
            parent = ts_node_parent(parent)
        }
        return false
    }

    private func leadingHoverComment(before start: Int) -> String? {
        var previous = text.lineRange(for: NSRange(location: start, length: 0)).location
        var comments: [String] = []
        for _ in 0..<24 where previous > 0 {
            let line = text.lineRange(for: NSRange(location: previous - 1, length: 1))
            guard line.length <= 2_048 else { break }
            let value = text.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            previous = line.location
            if value.hasPrefix("//") {
                comments.append(value.drop(while: { $0 == "/" || $0 == "!" }).trimmingCharacters(in: .whitespaces))
            } else if comments.isEmpty, value.hasSuffix("*/") {
                let lower = max(0, NSMaxRange(line) - 8_192)
                let search = NSRange(location: lower, length: NSMaxRange(line) - lower)
                let opening = text.range(of: "/*", options: .backwards, range: search)
                guard opening.location != NSNotFound else { break }
                let firstLine = text.lineRange(for: NSRange(location: opening.location, length: 0)).location
                let prefix = text.substring(with: NSRange(location: firstLine, length: opening.location - firstLine))
                guard prefix.trimmingCharacters(in: .whitespaces).isEmpty else { break }
                let block = text.substring(with: NSRange(location: opening.location, length: NSMaxRange(line) - opening.location))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Self.nonEmptyHoverDoc(block.dropFirst(2).dropLast(2).components(separatedBy: .newlines).map {
                    $0.trimmingCharacters(in: .whitespaces).drop(while: { $0 == "*" }).trimmingCharacters(in: .whitespaces)
                }.joined(separator: "\n"))
            } else {
                break
            }
        }
        return Self.nonEmptyHoverDoc(comments.reversed().joined(separator: "\n"))
    }

    private func pythonDocstring(in body: TSNode, language: DocumentLanguage) -> String? {
        guard language == .python, !ts_node_is_null(body) else { return nil }
        let first = ts_node_named_child(body, 0)
        let literal = Self.nodeType(first) == "expression_statement" ? ts_node_named_child(first, 0) : first
        guard Self.nodeType(literal) == "string" else { return nil }
        let range = utf16Range(of: literal)
        guard range.length <= 8_192 else { return nil }
        let value = text.substring(with: range).drop(while: { $0.isLetter })
        for quote in ["\"\"\"", "'''", "\"", "'"] where value.hasPrefix(quote) && value.hasSuffix(quote) {
            return Self.nonEmptyHoverDoc(value.dropFirst(quote.count).dropLast(quote.count).components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n"))
        }
        return nil
    }

    private static func nonEmptyHoverDoc(_ value: String) -> String? {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func nodeType(_ node: TSNode) -> String {
        ts_node_is_null(node) ? "" : String(cString: ts_node_type(node))
    }

    private static func field(_ name: StaticString, of node: TSNode) -> TSNode {
        guard !ts_node_is_null(node) else { return node }
        return name.withUTF8Buffer { bytes in
            bytes.withMemoryRebound(to: CChar.self) {
                ts_node_child_by_field_name(node, $0.baseAddress, UInt32($0.count))
            }
        }
    }

    private static func canContainDeclarations(_ type: String) -> Bool {
        switch type {
        case "block", "class_body", "enum_class_body", "protocol_body", "interface_body", "enum_body",
             "enum_variant_list", "field_declaration_list", "declaration_list", "statement_block",
             "function_body", "statements", "package_clause", "source_file", "program", "module",
             "type_declaration", "type_spec", "struct_type", "interface_type", "var_declaration",
             "var_spec_list", "const_declaration", "class_declaration", "abstract_class_declaration",
             "interface_declaration", "enum_declaration", "protocol_declaration", "class_definition",
             "function_declaration", "function_definition", "decorated_definition", "function_item",
             "method_declaration", "method_definition", "impl_item", "mod_item", "struct_item", "enum_item",
             "union_item", "trait_item", "lexical_declaration", "variable_declaration",
             "expression_statement", "export_statement", "ambient_declaration", "internal_module", "ERROR":
            return true
        default:
            return false
        }
    }

    static func symbol(
        for node: TSNode, type: String
    ) -> (kind: SyntaxDocumentSymbol.Kind, field: StaticString)? {
        let kind: SyntaxDocumentSymbol.Kind
        var name: StaticString = "name"
        switch type {
        case "class_declaration", "abstract_class_declaration", "class_definition", "protocol_declaration",
             "interface_declaration", "enum_declaration", "type_alias_declaration", "typealias_declaration",
             "type_alias", "type_spec", "type_item", "struct_item", "union_item", "enum_item", "trait_item":
            kind = .type
        case "type_alias_statement":
            kind = .type
            name = "left"
        case "method_declaration", "method_definition", "method_signature", "method_elem",
             "abstract_method_signature", "function_signature_item", "protocol_function_declaration":
            kind = .method
        case "function_declaration", "function_definition", "function_item", "function_signature",
             "macro_definition", "macro_declaration", "init_declaration", "deinit_declaration":
            kind = isTypeMember(node) ? .method : .function
        case "property_declaration":
            guard !isLocal(node) else { return nil }
            kind = isTypeMember(node) ? .property : .variable
        case "field_declaration", "protocol_property_declaration", "property_signature", "public_field_definition":
            kind = .property
        case "const_spec", "const_item", "static_item", "enum_entry", "enum_variant", "enum_assignment":
            kind = .constant
        case "var_spec":
            guard !isLocal(node) else { return nil }
            kind = .variable
        case "variable_declarator":
            guard !isLocal(node) else { return nil }
            let value = nodeType(field("value", of: node))
            let binding = nodeType(field("kind", of: ts_node_parent(node)))
            if value == "arrow_function" || value == "function_expression" { kind = .function }
            else { kind = binding == "const" ? .constant : .variable }
        case "assignment":
            let target = field("left", of: node)
            guard !isLocal(node), nodeType(target) == "identifier" else { return nil }
            kind = isTypeMember(node) ? .property : .variable
            name = "left"
        case "package_clause", "mod_item", "internal_module":
            kind = .namespace
        case "module" where !ts_node_is_null(field("name", of: node)):
            kind = .namespace
        default:
            return nil
        }
        return (kind, name)
    }

    static func nameNodes(for node: TSNode, field fieldName: StaticString) -> [TSNode] {
        let fieldNode = field(fieldName, of: node)
        if !ts_node_is_null(fieldNode) {
            let kind = nodeType(fieldNode)
            if ["pattern", "object_pattern", "array_pattern"].contains(kind) {
                var pending = [fieldNode]
                var names: [TSNode] = []
                while let next = pending.popLast() {
                    switch nodeType(next) {
                    case "identifier", "simple_identifier", "shorthand_property_identifier_pattern", "wildcard_pattern":
                        names.append(next)
                    case "pattern", "object_pattern", "array_pattern", "rest_pattern":
                        for index in (0..<ts_node_named_child_count(next)).reversed() {
                            pending.append(ts_node_named_child(next, index))
                        }
                    case "pair_pattern":
                        let value = field("value", of: next)
                        if !ts_node_is_null(value) { pending.append(value) }
                    case "assignment_pattern", "object_assignment_pattern":
                        let left = field("left", of: next)
                        if !ts_node_is_null(left) { pending.append(left) }
                    default:
                        break
                    }
                }
                return names
            }
            if ["var_spec", "const_spec", "field_declaration", "enum_entry"].contains(nodeType(node)) {
                let fieldName = fieldName.withUTF8Buffer { String(decoding: $0, as: UTF8.self) }
                return (0..<ts_node_child_count(node)).compactMap { index in
                    guard let label = ts_node_field_name_for_child(node, index), String(cString: label) == fieldName else {
                        return nil
                    }
                    let child = ts_node_child(node, index)
                    return ts_node_is_named(child) ? child : nil
                }
            }
            return [fieldNode]
        }
        for index in 0..<ts_node_child_count(node) {
            let child = ts_node_child(node, index)
            if ["package_identifier", "simple_identifier", "init", "deinit"].contains(nodeType(child)) { return [child] }
        }
        return []
    }

    private static func isTypeMember(_ node: TSNode) -> Bool {
        var parent = ts_node_parent(node)
        while !ts_node_is_null(parent) {
            let kind = nodeType(parent)
            if kind == "impl_item" || kind == "struct_item" || kind == "trait_item" ||
                kind == "class_declaration" || kind == "class_definition" { return true }
            if isCallable(kind) { return false }
            parent = ts_node_parent(parent)
        }
        return false
    }

    private static func isLocal(_ node: TSNode) -> Bool {
        var parent = ts_node_parent(node)
        while !ts_node_is_null(parent) {
            let kind = nodeType(parent)
            if isCallable(kind) { return true }
            parent = ts_node_parent(parent)
        }
        return false
    }

    private static func isCallable(_ type: String) -> Bool {
        switch type {
        case "function_declaration", "function_definition", "function_item", "method_declaration",
             "method_definition", "init_declaration", "deinit_declaration":
            return true
        default:
            return false
        }
    }
}

enum FallbackDocumentSymbols {
    static func extract(from document: Document) -> [SyntaxDocumentSymbol] {
        let source = document.content as NSString
        if document.language == .markdown {
            var symbols: [SyntaxDocumentSymbol] = []
            FallbackFolds.scanMarkdown(source) { heading in
                guard heading.title.length > 0 else { return }
                symbols.append(.init(name: source.substring(with: heading.title), kind: .heading,
                                     range: heading.title, line: heading.line.number))
            }
            return symbols
        }
        guard [.ini, .toml, .makefile, .just].contains(document.language) else { return [] }
        var symbols: [SyntaxDocumentSymbol] = []
        FallbackFolds.scanLines(source) { line, start, contentEnd, _ in
            let full = NSRange(location: start, length: contentEnd - start)
            let text = source.substring(with: full)
            let name: String
            switch document.language {
            case .ini, .toml:
                let heading = text.trimmingCharacters(in: .whitespaces)
                guard heading.hasPrefix("["), let close = heading.firstIndex(of: "]") else { return }
                name = heading[..<close].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "[")))
            default:
                guard text.first?.isWhitespace == false, text.first != "#",
                      let colon = text.firstIndex(of: ":"), !text[..<colon].contains("="),
                      colon == text.index(before: text.endIndex) || text[text.index(after: colon)] != "=" else { return }
                name = text[..<colon].trimmingCharacters(in: .whitespaces)
            }
            guard !name.isEmpty else { return }
            let range = source.range(of: name, options: [], range: full)
            if range.location != NSNotFound {
                symbols.append(.init(name: name, kind: .section, range: range, line: line))
            }
        }
        return symbols
    }
}
