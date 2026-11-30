import Foundation
import LiteEditCore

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

    func projectRoot(from directory: URL) -> URL? {
        if self == .gopls {
            // An enclosing Go workspace takes precedence over an individual module.
            return Self.findRoot(from: directory, markers: ["go.work"]) ??
                Self.findRoot(from: directory, markers: ["go.mod"])
        }
        return Self.findRoot(from: directory, markers: rootMarkers)
    }

    private static func findRoot(from directory: URL, markers: [String]) -> URL? {
        var cursor = LSPFileURI.canonicalURL(directory)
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

package struct LanguageServerSessionKey: Hashable, Sendable {
    package let root: URL
    package let serverID: String

    package init(root: URL, serverID: String) {
        self.root = LSPFileURI.canonicalURL(root)
        self.serverID = serverID
    }
}

struct LanguageServerLaunch: Sendable {
    let key: LanguageServerSessionKey
    let preset: LanguageServerPreset?
    let executablePath: String?
    let arguments: [String]
    let workspace: URL?

    init?(document: Document, workspace: URL?, configuration: LanguageServerConfiguration?) {
        guard let file = document.fileURL, LSPDocumentSync.languageID(for: document) != nil,
              configuration?.enabled != false else { return nil }
        let language = LSPDocumentSync.documentLanguage(for: document)
        let defaultPreset = LanguageServerPreset.defaultPreset(for: language)
        let preset = configuration?.presetID.flatMap(LanguageServerPreset.init(rawValue:))
            .flatMap { $0.languages.contains(language) ? $0 : nil } ?? defaultPreset
        let path = configuration?.executablePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executablePath = path?.isEmpty == false ? path : nil
        guard preset != nil || executablePath != nil else { return nil }

        let enclosing = LSPFileURI.canonicalURL(file).deletingLastPathComponent()
        let workspace = workspace.map(LSPFileURI.canonicalURL).flatMap { enclosing.isInside($0) ? $0 : nil }
        let root = preset?.projectRoot(from: enclosing) ?? workspace ?? enclosing
        let usesCustomIdentity = executablePath != nil || configuration?.arguments != nil
        let serverID = usesCustomIdentity ? "custom.\(language.rawValue)" : preset?.rawValue ?? language.rawValue
        self.init(key: .init(root: root, serverID: serverID), preset: preset, executablePath: executablePath,
                  arguments: configuration?.arguments ?? preset?.arguments ?? [], workspace: workspace)
    }

    init(key: LanguageServerSessionKey, preset: LanguageServerPreset?, executablePath: String?,
         arguments: [String], workspace: URL?) {
        self.key = key
        self.preset = preset
        self.executablePath = executablePath
        self.arguments = arguments
        self.workspace = workspace
    }

    func sameServer(as other: Self) -> Bool {
        key == other.key && preset == other.preset && executablePath == other.executablePath &&
            arguments == other.arguments
    }
}

extension URL {
    func isInside(_ directory: URL) -> Bool {
        path == directory.path || path.hasPrefix(directory.path == "/" ? "/" : directory.path + "/")
    }
}
