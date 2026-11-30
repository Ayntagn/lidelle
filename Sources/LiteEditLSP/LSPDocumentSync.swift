import Foundation
import LiteEditCore

// Used exclusively by the connection actor. Staging changes and writing them
// before a document request share the same ordered stdin queue.
struct LSPDocumentSync {
    typealias Notify = (String, JSONValue) throws -> Void

    struct Options: Sendable {
        var openClose = true
        var change = 1
        var save = true
        var includeTextOnSave = false

        init() {}

        init(_ capability: JSONValue?) {
            switch capability {
            case .integer(let change):
                self.change = change
                openClose = change != 0
                save = false
            default:
                openClose = capability?["openClose"] == .bool(true)
                if case .integer(let kind) = capability?["change"] { change = kind }
                else { change = 0 }
                switch capability?["save"] {
                case .bool(true), .object: save = true
                default: save = false
                }
                includeTextOnSave = capability?["save"]?["includeText"] == .bool(true)
            }
        }
    }

    private struct OpenDocument {
        let uri: String
        var sent: Document
        var staged: Document?
    }

    private var documents: [DocumentID: OpenDocument] = [:]
    private var owners: [String: DocumentID] = [:]
    var options = Options()
    var encoding = LSPPositionEncoding.utf16
    var incremental: Bool {
        get { options.change == 2 }
        set { options.change = newValue ? 2 : 1 }
    }
    var includeTextOnSave: Bool {
        get { options.includeTextOnSave }
        set { options.includeTextOnSave = newValue }
    }

    static func languageID(for document: Document) -> String? {
        guard document.isContentLoaded, !document.isAssetPlaceholder, document.allowsLanguageAutomation,
              let file = document.fileURL else { return nil }
        let language = documentLanguage(for: document)
        if document.languageOverride == nil, language == .go {
            switch file.lastPathComponent {
            case "go.mod", "go.work": return file.lastPathComponent
            default: break
            }
        }
        switch (language, file.pathExtension.lowercased()) {
        case (.javascript, "jsx"): return "javascriptreact"
        case (.typescript, "tsx"): return "typescriptreact"
        case (.plainText, _): return "plaintext"
        case (.shell, _): return "shellscript"
        default: return language.rawValue
        }
    }

    static func documentLanguage(for document: Document) -> DocumentLanguage {
        guard document.languageOverride == nil, let file = document.fileURL else { return document.language }
        switch file.lastPathComponent {
        case "go.mod", "go.work": return .go
        default: return document.language
        }
    }

    mutating func synchronize(_ document: Document, notify: Notify) throws -> String {
        guard let url = document.fileURL, let language = Self.languageID(for: document) else {
            throw LSPConnectionError.unsupportedDocument
        }
        let uri = LSPFileURI.encode(url)
        if let current = documents[document.id] {
            guard (current.staged?.revision ?? current.sent.revision) <= document.revision else {
                throw LSPConnectionError.staleDocument
            }
            if current.uri == uri, Self.languageID(for: current.sent) == language {
                if current.sent.revision < document.revision {
                    try publish(document, for: current, notify: notify)
                    documents[document.id] = OpenDocument(uri: uri, sent: document, staged: nil)
                }
                return uri
            }
            try close(document.id, notify: notify)
        }
        if let owner = owners[uri] { try close(owner, notify: notify) }
        if options.openClose {
            try notify("textDocument/didOpen", .object(["textDocument": .object([
                "uri": .string(uri), "languageId": .string(language),
                "version": .integer(document.revision), "text": .string(document.content),
            ])]))
        }
        documents[document.id] = OpenDocument(uri: uri, sent: document, staged: nil)
        owners[uri] = document.id
        return uri
    }

    mutating func stage(_ document: Document) -> Bool {
        guard var current = documents[document.id],
              document.fileURL == current.sent.fileURL, Self.languageID(for: current.sent) == Self.languageID(for: document),
              document.revision > (current.staged?.revision ?? current.sent.revision) else { return false }
        current.staged = document
        documents[document.id] = current
        return true
    }

    mutating func flush(_ id: DocumentID, notify: Notify) throws {
        guard let staged = documents[id]?.staged else { return }
        _ = try synchronize(staged, notify: notify)
    }

    mutating func save(_ document: Document, notify: Notify) throws {
        let uri = try synchronize(document, notify: notify)
        guard options.save else { return }
        var params: [String: JSONValue] = ["textDocument": .object(["uri": .string(uri)])]
        if includeTextOnSave { params["text"] = .string(document.savedContent) }
        try notify("textDocument/didSave", .object(params))
    }

    mutating func close(_ id: DocumentID, notify: Notify) throws {
        guard let current = documents[id] else { return }
        if options.openClose {
            try notify("textDocument/didClose", .object(["textDocument": .object(["uri": .string(current.uri)])]))
        }
        documents[id] = nil
        owners[current.uri] = nil
    }

    func matches(_ document: Document, uri: String) -> Bool {
        guard let current = documents[document.id], current.uri == uri else { return false }
        return current.staged == nil && current.sent.revision == document.revision &&
            Self.languageID(for: current.sent) == Self.languageID(for: document)
    }

    func text(for uri: String) -> String? {
        guard let id = owners[uri] else { return nil }
        return documents[id]?.sent.content
    }

    private func publish(_ document: Document, for current: OpenDocument, notify: Notify) throws {
        guard options.change == 1 || options.change == 2 else { return }
        var change: [String: JSONValue] = ["text": .string(document.content)]
        if incremental {
            let previous = current.sent.content
            let oldRange = NSRange(location: 0, length: previous.utf16.count)
            guard let range = LSPRange(utf16Range: oldRange, in: previous) else {
                throw LSPConnectionError.invalidPosition
            }
            let nativeRange = encoding == .utf8
                ? try LSPUTF8Coordinates(previous).convert(range, direction: .toWire) : range
            change["range"] = try JSONValue.from(nativeRange)
        }
        try notify("textDocument/didChange", .object([
            "textDocument": .object(["uri": .string(current.uri), "version": .integer(document.revision)]),
            "contentChanges": .array([.object(change)]),
        ]))
    }
}
