import Darwin
import Foundation

/// Swift's lazy static initialization serializes the first load of each image.
/// The image, table storage and TSLanguage must outlive every parser and tree.
enum ExternalGrammar: String, CaseIterable {
    case swift
    case typescript
    case tsx

    struct Loaded: @unchecked Sendable {
        let language: OpaquePointer
        let decodeNanoseconds: UInt64
    }

    private static let swiftImage = Result { try ExternalGrammar.swift.openBundled() }
    private static let typescriptImage = Result { try ExternalGrammar.typescript.openBundled() }
    private static let tsxImage = Result { try ExternalGrammar.tsx.openBundled() }

    var imageName: String {
        switch self {
        case .swift: return "libLiteEditGrammarSwift.dylib"
        case .typescript: return "libLiteEditGrammarTypeScript.dylib"
        case .tsx: return "libLiteEditGrammarTSX.dylib"
        }
    }

    func load() throws -> Loaded {
        switch self {
        case .swift: return try Self.swiftImage.get()
        case .typescript: return try Self.typescriptImage.get()
        case .tsx: return try Self.tsxImage.get()
        }
    }

    private func openBundled() throws -> Loaded {
        let resources = try LanguageRegistry.resources()
        let directory: URL
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let frameworks = Bundle.main.privateFrameworksURL else {
                throw LoadError.missingImage(imageName)
            }
            directory = frameworks
        } else {
            directory = resources.bundleURL.deletingLastPathComponent()
        }
        return try open(blob: blob(in: resources), directory: directory)
    }

    func blob(in resources: Bundle) throws -> Data {
        guard let url = resources.url(forResource: rawValue, withExtension: "lzfse", subdirectory: "GrammarTables") else {
            throw LoadError.missingTables(rawValue)
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    func open(blob: Data, directory: URL) throws -> Loaded {
        let path = directory.appendingPathComponent(imageName).path
        guard let image = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? path
            throw LoadError.missingImage(detail)
        }
        var retainImage = false
        defer { if !retainImage { dlclose(image) } }
        guard let symbol = dlsym(image, "liteedit_grammar_v1") else {
            throw LoadError.missingEntry(imageName)
        }
        typealias Entry = @convention(c) (UnsafeRawPointer?, Int, UnsafeMutablePointer<UInt64>) -> OpaquePointer?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        var decodeNanoseconds: UInt64 = 0
        guard let language = blob.withUnsafeBytes({ entry($0.baseAddress, $0.count, &decodeNanoseconds) }) else {
            throw LoadError.invalidTables(rawValue)
        }
        retainImage = true
        return Loaded(language: language, decodeNanoseconds: decodeNanoseconds)
    }

    enum LoadError: LocalizedError, Equatable {
        case missingImage(String)
        case missingEntry(String)
        case missingTables(String)
        case invalidTables(String)

        var errorDescription: String? {
            switch self {
            case let .missingImage(detail): return "Could not load Tree-sitter grammar: \(detail)"
            case let .missingEntry(image): return "Missing v1 Tree-sitter entry point in \(image)."
            case let .missingTables(language): return "Missing compressed Tree-sitter tables for \(language)."
            case let .invalidTables(language): return "Could not validate compressed Tree-sitter tables for \(language)."
            }
        }
    }
}
