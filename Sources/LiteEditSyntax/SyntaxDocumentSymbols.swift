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
    func documentSymbols() -> [SyntaxDocumentSymbol] {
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
            if visited & 2047 == 0, Task.isCancelled { return [] }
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
                    if !Task.isCancelled {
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

    private static func nodeType(_ node: TSNode) -> String {
        ts_node_is_null(node) ? "" : String(cString: ts_node_type(node))
    }

    private static func field(_ name: StaticString, of node: TSNode) -> TSNode {
        name.withUTF8Buffer { bytes in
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

    private static func symbol(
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

    private static func nameNodes(for node: TSNode, field fieldName: StaticString) -> [TSNode] {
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
