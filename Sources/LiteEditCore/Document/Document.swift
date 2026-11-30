import Foundation

package struct DocumentID: Hashable, Codable, Sendable {
    private let value: UUID

    package init() { value = UUID() }
}

package struct Document: Identifiable, Sendable {
    package let id = DocumentID()
    package private(set) var fileURL: URL?
    package private(set) var content: String
    package private(set) var savedContent: String
    package private(set) var revision = 0
    package private(set) var language: DocumentLanguage
    package private(set) var isModified = false
    package private(set) var isStreaming = false
    package private(set) var inputWasTruncated = false
    package private(set) var isAssetPlaceholder = false
    // Restored inactive tabs may have only metadata until they are needed.
    package private(set) var isContentLoaded = true
    private var conflictsWithDisk = false
    private var languageOverride: DocumentLanguage?

    package init(fileURL: URL? = nil, content: String = "", language: DocumentLanguage? = nil) {
        self.fileURL = fileURL
        self.content = content
        self.savedContent = content
        self.language = language ?? fileURL.map(DocumentLanguage.detect) ?? .plainText
        self.languageOverride = language
    }

    init(streaming: Bool) {
        self.init()
        isStreaming = streaming
    }

    package init(assetURL: URL) {
        self.init(fileURL: assetURL)
        isAssetPlaceholder = true
    }

    mutating func openAssetSource() throws {
        guard isAssetPlaceholder, let fileURL else { return }
        let source = try Self.read(fileURL)
        isAssetPlaceholder = false
        content = source
        savedContent = source
        revision += 1
    }

    mutating func finishStreaming(truncated: Bool) {
        isStreaming = false
        inputWasTruncated = truncated
    }

    init(deferredFileURL: URL) {
        self.init(fileURL: deferredFileURL)
        isContentLoaded = false
    }

    mutating func loadContent() throws {
        guard !isContentLoaded, let fileURL else { return }
        let text = try Self.read(fileURL)
        content = text
        savedContent = text
        isContentLoaded = true
    }

    package var displayName: String { fileURL?.lastPathComponent ?? "Untitled" }
    package var title: String { isModified ? "\(displayName) •" : displayName }

    @discardableResult
    package mutating func updateContent(_ content: String) -> Bool {
        guard isContentLoaded, !Self.sameBytes(self.content, content) else { return false }
        self.content = content
        revision += 1
        isModified = !Self.sameBytes(content, savedContent)
        return true
    }

    private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        // Swift String equality also equates differently encoded canonical forms.
        lhs == rhs && lhs.utf8.elementsEqual(rhs.utf8)
    }

    package static func open(url: URL) throws -> Document {
        try Document(fileURL: url, content: read(url))
    }

    private static func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    package mutating func save() throws {
        guard let fileURL else { return }
        try save(to: fileURL)
    }

    package mutating func save(to url: URL) throws {
        guard !isStreaming, !isAssetPlaceholder else { throw CocoaError(.fileWriteNoPermission) }
        try loadContent()
        if conflictsWithDisk, fileURL?.standardizedFileURL == url.standardizedFileURL {
            throw DocumentDiskConflict(fileName: displayName)
        }
        try content.write(to: url, atomically: true, encoding: .utf8)
        fileURL = url
        language = languageOverride ?? DocumentLanguage.detect(for: url)
        savedContent = content
        isModified = false
        conflictsWithDisk = false
    }

    mutating func setLanguage(_ override: DocumentLanguage?) -> Bool {
        languageOverride = override
        let updated = override ?? fileURL.map(DocumentLanguage.detect) ?? .plainText
        guard language != updated else { return false }
        language = updated
        return true
    }

    mutating func reconcileDiskContents(_ replacement: String?) -> Bool {
        guard let replacement else {
            conflictsWithDisk = true
            return false
        }
        if isModified {
            conflictsWithDisk = !Self.sameBytes(replacement, savedContent)
            return false
        }
        conflictsWithDisk = false
        savedContent = replacement
        return updateContent(replacement)
    }
}

private struct DocumentDiskConflict: LocalizedError {
    let fileName: String

    var errorDescription: String? { "\(fileName) changed on disk." }
    var recoverySuggestion: String? { "Use Save As to keep this buffer in a different file." }
}
