import Foundation

package enum LanguageServerPreset: String, CaseIterable, Sendable {
    case gopls
    case sourcekitLSP = "sourcekit-lsp"
    case rustAnalyzer = "rust-analyzer"
    case typescriptLanguageServer = "typescript-language-server"
    case pyright = "pyright-langserver"
    case ruff

    package var languages: [DocumentLanguage] {
        switch self {
        case .gopls: return [.go]
        case .sourcekitLSP: return [.swift]
        case .rustAnalyzer: return [.rust]
        case .typescriptLanguageServer: return [.typescript, .javascript]
        case .pyright, .ruff: return [.python]
        }
    }

    package var arguments: [String] {
        switch self {
        case .typescriptLanguageServer, .pyright: return ["--stdio"]
        case .ruff: return ["server"]
        default: return []
        }
    }

    package var rootMarkers: [String] {
        switch self {
        case .gopls: return ["go.work", "go.mod"]
        case .sourcekitLSP: return ["Package.swift", "compile_commands.json", ".git"]
        case .rustAnalyzer: return ["Cargo.toml"]
        case .typescriptLanguageServer: return ["tsconfig.json", "jsconfig.json", "package.json"]
        case .pyright, .ruff: return ["pyproject.toml", "pyrightconfig.json", "setup.py", "requirements.txt", ".git"]
        }
    }

    package static func defaultPreset(for language: DocumentLanguage) -> Self? {
        allCases.first { $0.languages.contains(language) }
    }

    package static func presets(for language: DocumentLanguage) -> [Self] {
        allCases.filter { $0.languages.contains(language) }
    }

    package func projectRoot(from directory: URL) -> URL? {
        if self == .gopls {
            // An enclosing Go workspace takes precedence over an individual module.
            return Self.findRoot(from: directory, markers: ["go.work"]) ??
                Self.findRoot(from: directory, markers: ["go.mod"])
        }
        return Self.findRoot(from: directory, markers: rootMarkers)
    }

    private static func findRoot(from directory: URL, markers: [String]) -> URL? {
        var cursor = FileDocumentURI.canonicalURL(directory)
        while true {
            for marker in markers {
                var isDirectory: ObjCBool = false
                let found = FileManager.default.fileExists(
                    atPath: cursor.appendingPathComponent(marker).path, isDirectory: &isDirectory
                )
                if found && (marker == ".git" || !isDirectory.boolValue) { return cursor }
            }
            if cursor.path == "/" || cursor.path.isEmpty { return nil }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { return nil }
            cursor = parent
        }
    }
}
