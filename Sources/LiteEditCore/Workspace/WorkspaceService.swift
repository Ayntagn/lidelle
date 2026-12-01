import Foundation

package struct WorkspaceEntry: Sendable {
    package let url: URL
    package let relative: String
    package let isDirectory: Bool
    package let isSymbolicLink: Bool
}

@MainActor
package final class WorkspaceService {
    nonisolated package static let excludedNames: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", ".swiftpm",
        "Pods", "DerivedData", ".next", "__pycache__", ".cache",
        "build", "dist", ".DS_Store", ".Trash",
    ]

    private let events: EventBus
    package private(set) var rootURL: URL?
    package private(set) var fileIndex: [WorkspaceEntry] = []
    private var fileIndexReady = false

    package init(events: EventBus) {
        self.events = events
    }

    package func openFolder(_ url: URL) {
        rootURL = url.standardizedFileURL
        clearFileIndex()
        events.emit(.workspaceOpened(url.standardizedFileURL))
    }

    package func relativePath(for url: URL) -> String? {
        guard let rootURL else { return nil }
        return Self.relativePath(for: url, in: rootURL)
    }

    private nonisolated static func relativePath(for url: URL, in rootURL: URL) -> String? {
        let root = rootURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    package func children(of directory: URL, allowOutsideWorkspace: Bool = false) -> [WorkspaceEntry] {
        Self.children(of: directory, in: rootURL, allowOutsideWorkspace: allowOutsideWorkspace)
    }

    package nonisolated static func children(of directory: URL, in root: URL?,
                                             allowOutsideWorkspace: Bool = false) -> [WorkspaceEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        return urls.compactMap { url in
            guard !Self.excludedNames.contains(url.lastPathComponent) else { return nil }
            let relative = root.flatMap { relativePath(for: url, in: $0) }
                ?? (allowOutsideWorkspace ? url.lastPathComponent : nil)
            guard let relative else { return nil }
            let properties = try? url.resourceValues(forKeys: keys)
            return WorkspaceEntry(url: url, relative: relative,
                                  isDirectory: properties?.isDirectory ?? false,
                                  isSymbolicLink: properties?.isSymbolicLink ?? false)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }

    package func refreshFileIndex() {
        guard let rootURL else { return }
        fileIndex = files(in: rootURL)
        sortFileIndex()
        fileIndexReady = true
    }

    package func prepareFileIndex() {
        if !fileIndexReady { refreshFileIndex() }
    }

    package func clearFileIndex() {
        fileIndex.removeAll()
        fileIndexReady = false
    }

    package func refreshFileIndex(for changes: WorkspacePathChanges) {
        guard fileIndexReady, let rootURL, rootURL.path == changes.root.path else { return }
        if changes.requiresRescan || changes.entries.contains(where: { $0.path == rootURL.path }) {
            refreshFileIndex()
            return
        }
        guard !changes.entries.isEmpty else { return }
        let relatives = Set(changes.entries.compactMap { relativePath(for: $0) })

        func includesAncestor(of path: String, includingSelf: Bool) -> Bool {
            if includingSelf && relatives.contains(path) { return true }
            var cursor = path[...]
            while let slash = cursor.lastIndex(of: "/") {
                cursor = cursor[..<slash]
                if relatives.contains(String(cursor)) { return true }
            }
            return false
        }

        fileIndex.removeAll { includesAncestor(of: $0.relative, includingSelf: true) }
        for directory in changes.directories {
            for entry in children(of: directory) where relatives.contains(entry.relative)
                && !includesAncestor(of: entry.relative, includingSelf: false) {
                if !entry.isDirectory { fileIndex.append(entry) }
                else if !entry.isSymbolicLink { fileIndex.append(contentsOf: files(in: entry.url)) }
            }
        }
        sortFileIndex()
    }

    private func files(in root: URL) -> [WorkspaceEntry] {
        var files: [WorkspaceEntry] = []
        var directories = [root]
        while let directory = directories.popLast() {
            for entry in children(of: directory) {
                if !entry.isDirectory {
                    files.append(entry)
                } else if !entry.isSymbolicLink {
                    directories.append(entry.url)
                }
            }
        }
        return files
    }

    private func sortFileIndex() {
        fileIndex.sort { $0.relative.localizedCaseInsensitiveCompare($1.relative) == .orderedAscending }
    }

    package func rankedFiles(matching query: String) -> [WorkspaceEntry] {
        guard !query.isEmpty else { return fileIndex }
        let lower = query.lowercased()
        return fileIndex.compactMap { entry -> (WorkspaceEntry, Int, Int)? in
            var match = lower.startIndex
            for character in entry.relative.lowercased() where character == lower[match] {
                lower.formIndex(after: &match)
                if match == lower.endIndex { break }
            }
            guard match == lower.endIndex else { return nil }
            let name = entry.url.lastPathComponent.lowercased()
            let rank = name.hasPrefix(lower) ? 0 : name.contains(lower) ? 1 : 2
            return (entry, rank, entry.relative.count)
        }.sorted { ($0.1, $0.2) < ($1.1, $1.2) }.map(\.0)
    }
}
