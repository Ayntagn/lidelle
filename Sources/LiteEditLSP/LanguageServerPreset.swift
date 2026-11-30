import Foundation
import LiteEditCore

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
