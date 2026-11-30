import Foundation

package struct DocumentID: Hashable, Codable, Sendable {
    private let value: UUID

    package init() { value = UUID() }
}

package enum DocumentDiskState: Equatable, Sendable {
    case current, changed, missing, unreadable
}

enum DocumentDiskSnapshot: Sendable {
    case text(String), asset, missing, unreadable

    init(url: URL, asAsset: Bool) {
        do {
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
            guard values.isRegularFile == true, values.isReadable == true else {
                self = .unreadable
                return
            }
            self = asAsset ? .asset : .text(try String(contentsOf: url, encoding: .utf8))
        } catch {
            let cocoa = error as NSError
            self = cocoa.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(cocoa.code) ? .missing : .unreadable
        }
    }
}

package struct Document: Identifiable, Sendable {
    package let id = DocumentID()
    package private(set) var fileURL: URL?
    package private(set) var content: String
    package private(set) var savedContent: String
    package private(set) var savedRevision = 0
    package private(set) var revision = 0
    package private(set) var language: DocumentLanguage
    package private(set) var languageSource: LanguageDetectionSource
    package private(set) var isModified = false
    package private(set) var isStreaming = false
    package private(set) var inputWasTruncated = false
    package private(set) var isAssetPlaceholder = false
    // Restored inactive tabs may have only metadata until they are needed.
    package private(set) var isContentLoaded = true
    package private(set) var diskState: DocumentDiskState = .current
    package private(set) var diskComparisonContent: String?
    package private(set) var languageOverride: DocumentLanguage?
    private var streamingDetection: LanguageDetection?

    package init(fileURL: URL? = nil, content: String = "", language: DocumentLanguage? = nil) {
        self.fileURL = fileURL
        self.content = content
        self.savedContent = content
        let detection = LanguageDetector.detect(fileURL: fileURL, content: content, manual: language)
        self.language = detection.language
        self.languageSource = detection.source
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
        savedRevision += 1
        revision += 1
        redetectLanguage()
    }

    @discardableResult
    mutating func finishStreaming(truncated: Bool) -> Bool {
        let languageChanged = detectStreamingLanguage(complete: true)
        isStreaming = false
        inputWasTruncated = truncated
        return languageChanged
    }

    mutating func detectStreamingLanguage(complete: Bool = false) -> Bool {
        guard streamingDetection == nil else { return false }
        let detection = LanguageDetector.detectStream(content, complete: complete)
        let sampleFull = content.utf8.prefix(LanguageDetector.sampleByteLimit).count == LanguageDetector.sampleByteLimit
        guard detection.source != .fallback || sampleFull || complete else { return false }
        streamingDetection = detection
        return redetectLanguage()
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
        savedRevision += 1
        isContentLoaded = true
        redetectLanguage()
    }

    package var displayName: String { fileURL?.lastPathComponent ?? "Untitled" }
    package var title: String { isModified ? "\(displayName) •" : displayName }
    package var allowsLanguageAutomation: Bool { languageSource != .content }
    package var editorConfig: EditorConfigSettings? { fileURL.map(EditorConfigResolver.shared.settings(for:)) }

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
        if diskState == .changed || diskState == .unreadable, fileURL?.standardizedFileURL.path == url.standardizedFileURL.path {
            throw DocumentDiskConflict(fileName: displayName)
        }
        let output = EditorConfigResolver.shared.settings(for: url).applyingSavePolicy(to: content)
        try output.write(to: url, atomically: true, encoding: .utf8)
        fileURL = url
        streamingDetection = nil
        updateContent(output)
        redetectLanguage()
        updateSavedContent(content)
        isModified = false
        setDiskState(.current)
    }

    mutating func setLanguage(_ override: DocumentLanguage?) -> Bool {
        languageOverride = override
        return redetectLanguage()
    }

    @discardableResult
    mutating func redetectLanguage() -> Bool {
        let updated: LanguageDetection
        if languageOverride == nil, fileURL == nil, let streamingDetection {
            updated = streamingDetection
        } else {
            updated = LanguageDetector.detect(fileURL: fileURL, content: content, manual: languageOverride)
        }
        guard language != updated.language || languageSource != updated.source else { return false }
        language = updated.language
        languageSource = updated.source
        return true
    }

    mutating func reconcileDiskContents(_ snapshot: DocumentDiskSnapshot, hasUncommittedInput: Bool = false) {
        switch snapshot {
        case .missing: setDiskState(.missing)
        case .unreadable: setDiskState(.unreadable)
        case .asset: setDiskState(.current)
        case let .text(replacement):
            let protectsBuffer = isModified || hasUncommittedInput
            let matchesBuffer = protectsBuffer && !hasUncommittedInput && Self.sameBytes(replacement, content)
            if protectsBuffer, !matchesBuffer, !Self.sameBytes(replacement, savedContent) {
                setDiskState(.changed, comparison: replacement)
            } else if !protectsBuffer || matchesBuffer {
                reloadFromDisk(replacement)
            } else {
                setDiskState(.current)
            }
        }
    }

    mutating func resolveDiskChange(keepingLocal: Bool) {
        guard let diskComparisonContent else { return }
        if keepingLocal {
            updateSavedContent(diskComparisonContent)
            isModified = !Self.sameBytes(content, savedContent)
            setDiskState(.current)
        } else {
            reloadFromDisk(diskComparisonContent)
        }
    }

    mutating func relocate(to url: URL) {
        fileURL = url
        redetectLanguage()
    }

    private mutating func reloadFromDisk(_ replacement: String) {
        updateSavedContent(replacement)
        if updateContent(replacement) { redetectLanguage() }
        isModified = false
        setDiskState(.current)
    }

    private mutating func updateSavedContent(_ content: String) {
        guard !Self.sameBytes(savedContent, content) else { return }
        savedContent = content
        savedRevision += 1
    }

    private mutating func setDiskState(_ state: DocumentDiskState, comparison: String? = nil) {
        diskState = state
        diskComparisonContent = comparison
    }
}

package struct DocumentDiskConflict: LocalizedError {
    package let fileName: String

    package var errorDescription: String? { "\(fileName) changed on disk." }
}
