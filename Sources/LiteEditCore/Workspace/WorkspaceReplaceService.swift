import Foundation

package struct WorkspaceReplaceLinePreview: Equatable, Sendable {
    package let lineNumber: Int
    package let before: String
    package let after: String
    package let ranges: [NSRange]

    package init(lineNumber: Int, before: String, after: String, ranges: [NSRange]) {
        self.lineNumber = lineNumber
        self.before = before
        self.after = after
        self.ranges = ranges
    }
}

package struct WorkspaceReplaceTextEdit: Sendable {
    package let range: NSRange
    package let newText: String
}

package struct WorkspaceReplaceBufferEdit: Sendable {
    package let documentID: DocumentID
    package let revision: Int
    package let edits: [WorkspaceReplaceTextEdit]
}

package struct WorkspaceReplaceFilePreview: Sendable {
    package let fileURL: URL
    package let relativePath: String
    package let lines: [WorkspaceReplaceLinePreview]
    package var matchCount: Int { edits.count }

    fileprivate struct Buffer: Sendable {
        let id: DocumentID
        let revision: Int

        init(_ document: Document) {
            id = document.id
            revision = document.revision
        }
    }

    fileprivate enum Source: Sendable {
        case buffer(Buffer)
        case disk(Data, deferred: Buffer?)
    }

    fileprivate let canonicalPath: String
    fileprivate let source: Source
    fileprivate let edits: [WorkspaceReplaceTextEdit]
}

package struct WorkspaceReplacePlan: Sendable {
    package let files: [WorkspaceReplaceFilePreview]
}

package enum WorkspaceReplaceError: Error, Equatable {
    case stale(String)
    case duplicateBuffer(String)
    case invalidCaptureReference(String)
    case rollbackFailed(message: String, paths: [String])
}

package struct WorkspaceReplaceService: Sendable {
    package init() {}

    package func preview(
        root: URL, query: String, replacement: String,
        caseSensitive: Bool = false, wholeWord: Bool = false, useRegex: Bool = false,
        openDocuments: [Document] = []
    ) async throws -> WorkspaceReplacePlan {
        try Task.checkCancellation()
        guard !query.isEmpty else { return WorkspaceReplacePlan(files: []) }
        return try await WorkspaceSearchService.scan {
            let pattern = try SearchPattern(query: query, caseSensitive: caseSensitive, useRegex: useRegex,
                                            wholeWord: wholeWord)
            let template = try ReplacementTemplate(replacement, captureCount: useRegex ? pattern.captureCount : nil)
            let openFiles = Self.documentsByPath(openDocuments)
            let canonicalRoot = root.resolvingSymlinksInPath()
            let files = try WorkspaceSearchService.walk(root) { url, path -> WorkspaceReplaceFilePreview? in
                let canonicalPath = canonicalRoot.appendingPathComponent(path).path
                let open = openFiles[canonicalPath] ?? []
                let document = open.first
                guard document?.isStreaming != true, document?.isAssetPlaceholder != true else { return nil }

                let content: String
                let source: WorkspaceReplaceFilePreview.Source
                if let document, document.isContentLoaded {
                    content = document.content
                    source = .buffer(.init(document))
                } else {
                    guard let data = try WorkspaceSearchService.readTextData(url),
                          let text = String(data: data, encoding: .utf8) else { return nil }
                    content = text
                    source = .disk(data, deferred: document.map(WorkspaceReplaceFilePreview.Buffer.init))
                }

                var edits: [WorkspaceReplaceTextEdit] = []
                let lines = try WorkspaceSearchService.matchingLines(in: content) { line, lineRange, number
                    -> WorkspaceReplaceLinePreview? in
                    let text = line as NSString
                    var lineEdits: [WorkspaceReplaceTextEdit] = []
                    try pattern.forEachMatch(in: line) { range, match in
                        let updated = template.expand(match, in: text)
                        guard !text.substring(with: range).utf8.elementsEqual(updated.utf8) else { return }
                        lineEdits.append(.init(range: range, newText: updated))
                    }
                    guard !lineEdits.isEmpty else { return nil }
                    let after = try Self.applying(lineEdits, to: text, cancellable: true)
                    guard !line.utf8.elementsEqual(after.utf8) else { return nil }
                    for edit in lineEdits {
                        edits.append(.init(range: NSRange(location: lineRange.location + edit.range.location,
                                                          length: edit.range.length), newText: edit.newText))
                    }
                    return WorkspaceReplaceLinePreview(lineNumber: number, before: line, after: after,
                                                       ranges: lineEdits.map(\.range))
                }
                guard !edits.isEmpty else { return nil }
                guard open.count < 2 else { throw WorkspaceReplaceError.duplicateBuffer(path) }
                return WorkspaceReplaceFilePreview(fileURL: url.standardizedFileURL, relativePath: path,
                                                   lines: lines, canonicalPath: canonicalPath, source: source, edits: edits)
            }
            return WorkspaceReplacePlan(files: files)
        }
    }

    /// The editor callback applies the checked buffer edits as one batch or throws before publishing any.
    /// Closed files are written before publication and rolled back if a write or the buffer preflight fails.
    @MainActor
    package func apply(
        _ plan: WorkspaceReplacePlan, including included: Set<URL>, documents: DocumentStore,
        editBuffers: ([WorkspaceReplaceBufferEdit]) throws -> Void
    ) throws -> [URL] {
        try Task.checkCancellation()
        let paths = Set(included.map { $0.standardizedFileURL.path })
        let files = plan.files.filter { paths.contains($0.fileURL.path) }
        let deferred = try validate(files, documents: documents)
        if !deferred.isEmpty {
            try documents.loadDocumentContents(ids: deferred)
            guard try validate(files, documents: documents).isEmpty else {
                throw WorkspaceReplaceError.stale(files.first?.relativePath ?? "")
            }
        }

        var buffers: [WorkspaceReplaceBufferEdit] = []
        var written: [(file: WorkspaceReplaceFilePreview, original: Data, replacement: Data)] = []
        do {
            for file in files {
                let buffer: WorkspaceReplaceFilePreview.Buffer
                switch file.source {
                case let .buffer(snapshot):
                    buffer = snapshot
                case let .disk(original, deferred):
                    if let deferred {
                        buffer = deferred
                    } else {
                        let replacement = try Self.replacementData(for: file, original: original)
                        guard Self.diskMatches(file, original) else {
                            throw WorkspaceReplaceError.stale(file.relativePath)
                        }
                        try replacement.write(to: file.fileURL, options: .atomic)
                        written.append((file, original, replacement))
                        continue
                    }
                }
                buffers.append(.init(documentID: buffer.id, revision: buffer.revision, edits: file.edits))
            }
            try editBuffers(buffers)
        } catch {
            var failed: [String] = []
            for entry in written.reversed() {
                do {
                    guard Self.diskMatches(entry.file, entry.replacement) else {
                        throw WorkspaceReplaceError.stale(entry.file.relativePath)
                    }
                    try entry.original.write(to: entry.file.fileURL, options: .atomic)
                } catch {
                    failed.append(entry.file.relativePath)
                }
            }
            if !failed.isEmpty {
                throw WorkspaceReplaceError.rollbackFailed(message: error.localizedDescription, paths: failed)
            }
            throw error
        }
        return written.map { $0.file.fileURL }
    }

    @MainActor
    private func validate(_ files: [WorkspaceReplaceFilePreview], documents: DocumentStore) throws -> [DocumentID] {
        let openFiles = Self.documentsByPath(documents.documents)
        var deferred: [DocumentID] = []
        for file in files {
            let open = openFiles[file.canonicalPath] ?? []
            let stale = WorkspaceReplaceError.stale(file.relativePath)
            guard open.count < 2 else { throw stale }
            switch file.source {
            case let .buffer(snapshot):
                guard let current = open.first, matches(current, snapshot, documents: documents),
                      current.isContentLoaded else { throw stale }
            case let .disk(data, snapshot):
                guard Self.diskMatches(file, data) else { throw stale }
                if let snapshot {
                    guard let current = open.first, matches(current, snapshot, documents: documents) else { throw stale }
                    if current.isContentLoaded {
                        let original = String(decoding: data.dropFirst(Self.bomLength(in: data)), as: UTF8.self)
                        guard current.content.utf8.elementsEqual(original.utf8) else { throw stale }
                    } else {
                        deferred.append(current.id)
                    }
                } else {
                    guard open.isEmpty else { throw stale }
                    try documents.validateDiskWrite(to: file.fileURL)
                }
            }
        }
        return deferred
    }

    @MainActor
    private func matches(
        _ document: Document, _ snapshot: WorkspaceReplaceFilePreview.Buffer, documents: DocumentStore
    ) -> Bool {
        document.id == snapshot.id && document.revision == snapshot.revision &&
            !document.isStreaming && !document.isAssetPlaceholder && documents.hasUncommittedInput?(document.id) != true
    }

    private static func documentsByPath(_ documents: [Document]) -> [String: [Document]] {
        var files: [String: [Document]] = [:]
        for document in documents {
            guard let url = document.fileURL else { continue }
            files[url.resolvingSymlinksInPath().path, default: []].append(document)
        }
        return files
    }

    private static func diskMatches(_ file: WorkspaceReplaceFilePreview, _ snapshot: Data) -> Bool {
        // Directory traversal excludes symlinks. Recheck the destination with fresh
        // resource values so an external rename cannot silently redirect a write.
        let url = URL(fileURLWithPath: file.fileURL.path)
        guard url.resolvingSymlinksInPath().path == file.canonicalPath,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return false }
        return (try? Data(contentsOf: url)) == snapshot
    }

    private static func replacementData(for file: WorkspaceReplaceFilePreview, original: Data) throws -> Data {
        let bomLength = bomLength(in: original)
        let text = String(decoding: original.dropFirst(bomLength), as: UTF8.self)
        let replacement = try applying(file.edits, to: text as NSString, cancellable: false)
        var output = Data(original.prefix(bomLength))
        output.append(contentsOf: replacement.utf8)
        return output
    }

    private static func bomLength(in data: Data) -> Int {
        data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    }

    private static func applying(
        _ edits: [WorkspaceReplaceTextEdit], to text: NSString, cancellable: Bool
    ) throws -> String {
        var output = ""
        var cursor = 0
        for edit in edits {
            if cancellable { try Task.checkCancellation() }
            output += text.substring(with: NSRange(location: cursor, length: edit.range.location - cursor))
            output += edit.newText
            cursor = NSMaxRange(edit.range)
        }
        output += text.substring(from: cursor)
        return output
    }
}

private struct ReplacementTemplate {
    private enum Part {
        case literal(String)
        case capture(Int)
    }

    private let parts: [Part]

    init(_ template: String, captureCount: Int?) throws {
        guard let captureCount else {
            parts = [.literal(template)]
            return
        }
        var parts: [Part] = []
        var literal = ""
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            let next = template.index(after: index)
            if character == "\\", next < template.endIndex, ["\\", "$"].contains(template[next]) {
                literal.append(template[next])
                index = template.index(after: next)
            } else if character == "$" {
                var end = next
                while end < template.endIndex, template[end].isASCII, template[end].isNumber {
                    end = template.index(after: end)
                }
                if end > next {
                    guard let number = Int(template[next..<end]), number <= captureCount else {
                        throw WorkspaceReplaceError.invalidCaptureReference(String(template[index..<end]))
                    }
                    if !literal.isEmpty {
                        parts.append(.literal(literal))
                        literal = ""
                    }
                    parts.append(.capture(number))
                } else {
                    literal.append(character)
                }
                index = end
            } else {
                literal.append(character)
                index = next
            }
        }
        if !literal.isEmpty { parts.append(.literal(literal)) }
        self.parts = parts
    }

    func expand(_ match: NSTextCheckingResult?, in line: NSString) -> String {
        var output = ""
        for part in parts {
            switch part {
            case let .literal(text):
                output += text
            case let .capture(index):
                guard let range = match?.range(at: index), range.location != NSNotFound else { continue }
                output += line.substring(with: range)
            }
        }
        return output
    }
}
