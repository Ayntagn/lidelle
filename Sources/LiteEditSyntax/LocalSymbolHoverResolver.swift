import Foundation
import LiteEditCore

package actor LocalSymbolHoverResolver {
    package struct Reference: Equatable, Sendable {
        package let name: String
        package let qualifier: String?
        package let range: NSRange
    }

    package struct Declaration: Equatable, Sendable {
        package let name: String
        package let kind: SyntaxDocumentSymbol.Kind
        package let signature: String
        package let documentation: String?
        package let url: URL?
        package let range: NSRange
        package let line: Int
        package let navigationRange: NavigationRange
    }

    private struct Query: Hashable {
        let directory: URL
        let workspace: URL?
        let language: DocumentLanguage
        let name: String
        let qualifier: String?
        let goPackage: String?
        let excluded: Set<URL>
    }

    private struct Entry {
        let directoryDate: Date?
        let workspaceDate: Date?
        let expires: ContinuousClock.Instant
        let declarations: [Declaration]
    }

    private struct OpenQuery: Hashable {
        let id: DocumentID
        let revision: Int
        let language: DocumentLanguage
        let url: URL?
        let name: String
        let qualifier: String?
        let goPackage: String?
    }

    private static let identifierPattern = try! NSRegularExpression(pattern: #"[$_\p{L}][$_\p{L}\p{M}\p{N}]*"#)
    private static let goPackagePattern = try! NSRegularExpression(pattern: #"(?m)^\h*package\h+([\p{L}_][\p{L}\p{N}_]*)"#)
    private static let fileLimit = 150
    private static let fileByteLimit = 2_000_000
    private static let entryLimit = 2_000
    private static let openLimit = 24
    private static let readKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    private var cache: [Query: Entry] = [:]
    private var openCache: [OpenQuery: [Declaration]] = [:]

    package init() {}

    package func clearCache() {
        cache.removeAll()
        openCache.removeAll()
    }

    package nonisolated static func reference(in source: NSString, at offset: Int, allowEnd: Bool = false) -> Reference? {
        guard (0...source.length).contains(offset), source.length > 0 else { return nil }
        // Allow for a long identifier and its qualifier without scanning giant lines.
        let window = NSRange(location: max(0, offset - 384), length: min(source.length, offset + 192) - max(0, offset - 384))
        let snippet = source.substring(with: window)
        let matches = identifierPattern.matches(in: snippet, range: NSRange(location: 0, length: snippet.utf16.count))
        let localOffset = offset - window.location
        guard let index = matches.lastIndex(where: {
            NSLocationInRange(localOffset, $0.range) || allowEnd && NSMaxRange($0.range) == localOffset
        }) else { return nil }
        let range = matches[index].range
        let text = snippet as NSString
        let qualifier: String?
        if index > 0, NSMaxRange(matches[index - 1].range) == range.location - 1,
           text.character(at: range.location - 1) == 46 {
            qualifier = text.substring(with: matches[index - 1].range)
        } else {
            qualifier = nil
        }
        return .init(name: text.substring(with: range), qualifier: qualifier,
                     range: NSRange(location: range.location + window.location, length: range.length))
    }

    package func otherDeclarations(for reference: Reference, in document: Document, openDocuments: [Document],
                                   workspace: URL?) -> [Declaration] {
        let language = document.language
        guard Self.supports(language), !Task.isCancelled else { return [] }
        let workspace = workspace.map(FileDocumentURI.canonicalURL)
        let directory = document.fileURL.map(FileDocumentURI.canonicalURL)?.deletingLastPathComponent() ?? workspace
        let originalPackage = language == .go ? Self.goPackage(in: document.content) : nil
        let deadline = ContinuousClock.now + .milliseconds(70)
        let siblings = openDocuments.lazy.filter {
            $0.id != document.id && $0.language == language && !$0.isAssetPlaceholder
        }.prefix(Self.openLimit * 4)
        // Prefer open documents in the current directory, including their unsaved text.
        let nearby = siblings.filter { $0.fileURL.map(FileDocumentURI.canonicalURL)?.deletingLastPathComponent() == directory }.prefix(Self.openLimit)
        let distant = siblings.filter { $0.fileURL.map(FileDocumentURI.canonicalURL)?.deletingLastPathComponent() != directory }.prefix(Self.openLimit)
        let open = Array(nearby) + Array(distant.prefix(Self.openLimit - nearby.count))
        for candidate in open {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return [] }
            let sameDirectory = candidate.fileURL.map(FileDocumentURI.canonicalURL)?.deletingLastPathComponent() == directory
            let packageFilter = sameDirectory ? originalPackage : nil
            let key = OpenQuery(id: candidate.id, revision: candidate.revision, language: language, url: candidate.fileURL,
                                name: reference.name, qualifier: reference.qualifier, goPackage: packageFilter)
            if candidate.isContentLoaded, let cached = openCache[key] {
                if !cached.isEmpty { return cached }
                continue
            }
            let text: String
            if candidate.isContentLoaded {
                text = candidate.content
            } else if let url = candidate.fileURL, let source = Self.readSource(at: url) {
                text = source
            } else {
                continue
            }
            if let packageFilter, Self.goPackage(in: text) != packageFilter { continue }
            let result = Self.parse(text, url: candidate.fileURL, language: language, reference: reference, deadline: deadline)
            if candidate.isContentLoaded, !Task.isCancelled, ContinuousClock.now < deadline {
                if openCache.count == 48, let evicted = openCache.keys.first { openCache[evicted] = nil }
                openCache[key] = result
            }
            if !result.isEmpty { return result }
        }

        guard let directory, !Task.isCancelled else { return [] }
        let excluded = Set((open.compactMap(\.fileURL) + [document.fileURL].compactMap { $0 }).map(FileDocumentURI.canonicalURL))
        let query = Query(directory: directory, workspace: workspace, language: language, name: reference.name,
                          qualifier: reference.qualifier, goPackage: originalPackage, excluded: excluded)
        let directoryDate = Self.modificationDate(directory)
        let workspaceDate = workspace == directory ? directoryDate : workspace.flatMap(Self.modificationDate)
        if let entry = cache[query], entry.directoryDate == directoryDate, entry.workspaceDate == workspaceDate,
           entry.expires > .now { return entry.declarations }

        var scanned = 0
        let local = diskDeclarations(reference, in: directory, query: query, recursive: false, scanned: &scanned, deadline: deadline)
        let result: [Declaration]
        if local.isEmpty, let workspace {
            result = diskDeclarations(reference, in: workspace, query: query, recursive: true, scanned: &scanned, deadline: deadline)
        } else {
            result = local
        }
        // A directory mtime does not cover in-place writes to its existing files.
        if !Task.isCancelled, ContinuousClock.now < deadline {
            if cache.count >= 32 { cache = cache.filter { $0.value.expires > .now } }
            if cache.count >= 32, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
                cache[oldest] = nil
            }
            cache[query] = Entry(directoryDate: directoryDate, workspaceDate: workspaceDate,
                                 expires: .now + .seconds(2), declarations: result)
        }
        return result
    }

    private func diskDeclarations(_ reference: Reference, in directory: URL, query: Query, recursive: Bool,
                                  scanned: inout Int, deadline: ContinuousClock.Instant) -> [Declaration] {
        let options: FileManager.DirectoryEnumerationOptions = recursive ? [.skipsHiddenFiles, .skipsPackageDescendants]
            : [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants]
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(Self.readKeys),
                                                           options: options) else { return [] }
        var result: [Declaration] = []
        var visited = 0
        for case let url as URL in entries {
            visited += 1
            guard visited <= Self.entryLimit, scanned < Self.fileLimit, !Task.isCancelled,
                  ContinuousClock.now < deadline else { break }
            if WorkspaceService.excludedNames.contains(url.lastPathComponent) {
                entries.skipDescendants()
                continue
            }
            guard LanguageDetector.detect(fileURL: url).language == query.language,
                  !query.excluded.contains(where: { Self.sameFile($0, url) }),
                  !recursive || !Self.sameFile(url.deletingLastPathComponent(), query.directory) else { continue }
            scanned += 1
            guard let source = Self.readSource(at: url),
                  source.range(of: reference.name, options: .literal) != nil else { continue }
            if query.language == .go, let originalPackage = query.goPackage, !recursive,
               Self.goPackage(in: source) != originalPackage { continue }
            let declarations = Self.parse(source, url: url, language: query.language, reference: reference, deadline: deadline)
            result.append(contentsOf: declarations.prefix(8 - result.count))
            if result.count == 8 { break }
        }
        return result
    }

    nonisolated static func supports(_ language: DocumentLanguage) -> Bool {
        LanguageRegistry.supports(language) || language == .javascript
    }

    nonisolated static func parse(_ text: String, url: URL?, language: DocumentLanguage, reference: Reference,
                                  deadline: ContinuousClock.Instant) -> [Declaration] {
        guard !Task.isCancelled, ContinuousClock.now < deadline, text.utf8.count <= fileByteLimit,
              text.range(of: reference.name, options: .literal) != nil else { return [] }
        // JavaScript can use the TypeScript grammar for lookup without loading it during normal editing.
        let grammarLanguage: DocumentLanguage = language == .javascript ? .typescript : language
        let suffix = url?.pathExtension.lowercased()
        let cancellation = SyntaxCancellation()
        let timer = DispatchWorkItem { cancellation.cancel() }
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let nanoseconds = max(0, remaining.seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds)), execute: timer)
        defer { timer.cancel() }
        guard let session = try? TreeSitterDocumentSession(language: grammarLanguage, content: text, revision: 0,
                                                           registry: .shared, usesTSX: suffix == "tsx" || suffix == "jsx",
                                                           cancellation: cancellation), !cancellation.isCancelled else { return [] }
        return session.snapshot().hoverDeclarations(for: reference, at: url, language: language,
                                                     near: nil, cancellation: cancellation)
    }

    private nonisolated static func readSource(at url: URL) -> String? {
        guard let info = try? url.resourceValues(forKeys: readKeys), info.isRegularFile == true,
              info.isSymbolicLink != true, let size = info.fileSize, size <= fileByteLimit,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: fileByteLimit + 1), data.count <= fileByteLimit else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func goPackage(in source: String) -> String? {
        let text = source as NSString
        guard let match = goPackagePattern.firstMatch(in: source, range: NSRange(location: 0, length: min(text.length, 16_384))) else {
            return nil
        }
        return text.substring(with: match.range(at: 1))
    }

    private nonisolated static func modificationDate(_ url: URL) -> Date? {
        // Use a fresh URL because enumeration can leave resource values cached.
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private nonisolated static func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a == b { return true }
        guard a.lastPathComponent == b.lastPathComponent,
              let first = (try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject,
              let second = (try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject else {
            return false
        }
        return first.isEqual(second)
    }
}
