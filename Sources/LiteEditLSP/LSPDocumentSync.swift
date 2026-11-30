import Foundation
import LiteEditCore

// Used exclusively by the connection actor. Staging changes and writing them
// before a document request share the same ordered stdin queue.
struct LSPDocumentSync {
    typealias Notify = (String, JSONValue) throws -> Void

    private struct OpenDocument {
        let uri: String
        var sent: Document
        var staged: Document?
    }

    private var documents: [DocumentID: OpenDocument] = [:]
    private var owners: [String: DocumentID] = [:]
    var incremental = false
    var includeTextOnSave = false

    static func languageID(for document: Document) -> String? {
        guard document.isContentLoaded, document.allowsLanguageAutomation, let file = document.fileURL else { return nil }
        switch file.lastPathComponent {
        case "go.mod": return "go.mod"
        case "go.work": return "go.work"
        default: return document.language == .go ? "go" : nil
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
            if current.uri == uri {
                if current.sent.revision < document.revision {
                    try publish(document, for: current, notify: notify)
                    documents[document.id] = OpenDocument(uri: uri, sent: document, staged: nil)
                }
                return uri
            }
            try close(document.id, notify: notify)
        }
        if let owner = owners[uri] { try close(owner, notify: notify) }
        try notify("textDocument/didOpen", .object(["textDocument": .object([
            "uri": .string(uri), "languageId": .string(language),
            "version": .integer(document.revision), "text": .string(document.content),
        ])]))
        documents[document.id] = OpenDocument(uri: uri, sent: document, staged: nil)
        owners[uri] = document.id
        return uri
    }

    mutating func stage(_ document: Document) -> Bool {
        guard var current = documents[document.id],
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
        var params: [String: JSONValue] = ["textDocument": .object(["uri": .string(uri)])]
        if includeTextOnSave { params["text"] = .string(document.savedContent) }
        try notify("textDocument/didSave", .object(params))
    }

    mutating func close(_ id: DocumentID, notify: Notify) throws {
        guard let current = documents[id] else { return }
        try notify("textDocument/didClose", .object(["textDocument": .object(["uri": .string(current.uri)])]))
        documents[id] = nil
        owners[current.uri] = nil
    }

    func matches(_ document: Document, uri: String) -> Bool {
        guard let current = documents[document.id], current.uri == uri else { return false }
        return current.staged == nil && current.sent.revision == document.revision
    }

    private func publish(_ document: Document, for current: OpenDocument, notify: Notify) throws {
        var change: [String: JSONValue] = ["text": .string(document.content)]
        if incremental {
            let previous = current.sent.content
            let oldRange = NSRange(location: 0, length: previous.utf16.count)
            if let range = LSPRange(utf16Range: oldRange, in: previous) {
                change["range"] = try JSONValue.from(range)
            }
        }
        try notify("textDocument/didChange", .object([
            "textDocument": .object(["uri": .string(current.uri), "version": .integer(document.revision)]),
            "contentChanges": .array([.object(change)]),
        ]))
    }
}
