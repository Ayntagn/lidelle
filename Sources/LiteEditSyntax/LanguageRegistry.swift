import CTreeSitter
import CTreeSitterGo
import CTreeSitterPython
import CTreeSitterRust
import CTreeSitterSwift
import CTreeSitterTypeScript
import Foundation
import LiteEditCore

final class LanguageRegistry: @unchecked Sendable {
    static let shared = LanguageRegistry()
    static let supportedLanguages: Set<DocumentLanguage> = [.go, .swift, .rust, .typescript, .python]

    private let lock = NSLock()
    private var grammars: [DocumentLanguage: Result<TreeSitterGrammar, Error>] = [:]

    var loadedLanguages: Set<DocumentLanguage> {
        lock.withLock { Set(grammars.keys) }
    }

    static func supports(_ language: DocumentLanguage) -> Bool {
        supportedLanguages.contains(language)
    }

    func grammar(for language: DocumentLanguage) throws -> TreeSitterGrammar? {
        guard Self.supports(language) else { return nil }
        return try lock.withLock {
            if let cached = grammars[language] { return try cached.get() }
            let grammar = Result { try Self.load(language) }
            grammars[language] = grammar
            return try grammar.get()
        }
    }

    private static func load(_ language: DocumentLanguage) throws -> TreeSitterGrammar {
        let specification: (OpaquePointer?, [String])
        switch language {
        case .go: specification = (tree_sitter_go(), ["go"])
        case .swift: specification = (tree_sitter_swift(), ["swift"])
        case .rust: specification = (tree_sitter_rust(), ["rust"])
        case .typescript: specification = (tree_sitter_typescript(), ["javascript", "typescript"])
        case .python: specification = (tree_sitter_python(), ["python"])
        default: throw TreeSitterError.unsupportedLanguage(language)
        }

        guard let grammar = specification.0 else { throw TreeSitterError.unsupportedLanguage(language) }
        // SwiftPM lays out test resources next to its test bundle. build.sh puts
        // the same resource bundle inside the application's Resources directory.
        let bundle: Bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let url = Bundle.main.url(forResource: "LiteEdit_LiteEditSyntax", withExtension: "bundle"),
                  let resources = Bundle(url: url) else {
                throw TreeSitterError.missingQueryBundle
            }
            bundle = resources
        } else {
            bundle = Bundle.module
        }
        let query = try specification.1.map { name in
            guard let url = bundle.url(forResource: name, withExtension: "scm", subdirectory: "Queries") else {
                throw TreeSitterError.missingQuery(name)
            }
            return try String(contentsOf: url, encoding: .utf8)
        }.joined(separator: "\n")
        return try TreeSitterGrammar(language: grammar, name: language, source: query)
    }
}

enum TreeSitterError: LocalizedError {
    case unsupportedLanguage(DocumentLanguage)
    case missingQueryBundle
    case missingQuery(String)
    case invalidQuery(DocumentLanguage, offset: UInt32, code: UInt32)
    case unsupportedPredicate(String)
    case parserUnavailable
    case invalidEdit
    case inputTooLarge
    case parseFailed

    var errorDescription: String? {
        switch self {
        case let .unsupportedLanguage(language): return "Tree-sitter grammar unavailable for \(language.displayName)."
        case .missingQueryBundle: return "Missing LiteEdit Tree-sitter resource bundle."
        case let .missingQuery(name): return "Missing Tree-sitter query \(name).scm."
        case let .invalidQuery(language, offset, code):
            return "Invalid \(language.displayName) query at UTF-8 byte \(offset) (Tree-sitter error \(code))."
        case let .unsupportedPredicate(name): return "Unsupported Tree-sitter query predicate \(name)."
        case .parserUnavailable: return "Could not initialize a compatible Tree-sitter parser."
        case .invalidEdit: return "Tree-sitter edit does not match the current document revision or UTF-16 length."
        case .inputTooLarge: return "The document exceeds the Tree-sitter input size limit."
        case .parseFailed: return "Tree-sitter did not produce a syntax tree."
        }
    }
}

// Tree-sitter languages and compiled queries are immutable and thread-safe once
// created. Each execution uses its own query cursor.
final class TreeSitterGrammar: @unchecked Sendable {
    let language: OpaquePointer
    let query: OpaquePointer
    let captures: [TreeSitterCapture?]
    let predicates: [[TreeSitterPredicate]]
    let foldImportSymbols: Set<TSSymbol>

    init(language: OpaquePointer, name: DocumentLanguage, source: String) throws {
        var offset: UInt32 = 0
        var error = TSQueryErrorNone
        guard let query = source.withCString({
            ts_query_new(language, $0, UInt32(source.utf8.count), &offset, &error)
        }) else { throw TreeSitterError.invalidQuery(name, offset: offset, code: error.rawValue) }
        do {
            captures = (0..<ts_query_capture_count(query)).map { id in
                var length: UInt32 = 0
                guard let pointer = ts_query_capture_name_for_id(query, id, &length) else { return nil }
                let bytes = UnsafeRawBufferPointer(start: pointer, count: Int(length))
                return TreeSitterCapture(name: String(decoding: bytes, as: UTF8.self))
            }
            predicates = try (0..<ts_query_pattern_count(query)).map { try TreeSitterPredicate.compile(query, pattern: $0) }
        } catch {
            ts_query_delete(query)
            throw error
        }
        self.language = language
        self.query = query
        foldImportSymbols = Set(TreeSitterHighlightSnapshot.importTypes.compactMap { name in
            let count = UInt32(name.utf8.count)
            let symbol = name.withCString { ts_language_symbol_for_name(language, $0, count, true) }
            return symbol == 0 ? nil : symbol
        })
    }

    deinit { ts_query_delete(query) }
}
