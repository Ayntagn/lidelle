import Foundation

package enum WorkspaceFileOperation: Sendable {
    case newFile(name: String, in: URL)
    case newFolder(name: String, in: URL)
    case rename(URL, name: String)
    case duplicate(URL, name: String)
    case trash(URL)
}

package enum WorkspaceFileError: LocalizedError {
    case invalidName
    case outsideWorkspace
    case alreadyExists(String)

    package var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a valid file or folder name."
        case .outsideWorkspace: return "Choose a location in the open workspace."
        case let .alreadyExists(name): return "An item named \(name) already exists."
        }
    }
}

extension WorkspaceService {
    /// Returns the resulting item URL, including the system Trash location when available.
    package func perform(_ operation: WorkspaceFileOperation) throws -> URL {
        guard let rootURL else { throw WorkspaceFileError.outsideWorkspace }
        let files = FileManager.default

        func validateDirectory(_ directory: URL) throws {
            guard WorkspacePathChanges.accepts(directory, in: rootURL),
                  WorkspacePathChanges.accepts(directory.resolvingSymlinksInPath(), in: rootURL.resolvingSymlinksInPath())
            else { throw WorkspaceFileError.outsideWorkspace }
        }

        func validateItem(_ source: URL) throws {
            guard source.standardizedFileURL.path != rootURL.path,
                  WorkspacePathChanges.accepts(source, in: rootURL) else { throw WorkspaceFileError.outsideWorkspace }
            try validateDirectory(source.deletingLastPathComponent())
        }

        func destination(_ name: String, in directory: URL) throws -> URL {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  name != ".", name != "..", !name.contains("/"), !name.contains("\0")
            else { throw WorkspaceFileError.invalidName }
            try validateDirectory(directory)
            return directory.appendingPathComponent(name)
        }

        func requireVacant(_ url: URL) throws {
            // Also detect a dangling symlink, which fileExists follows.
            guard !files.fileExists(atPath: url.path),
                  (try? files.destinationOfSymbolicLink(atPath: url.path)) == nil else {
                throw WorkspaceFileError.alreadyExists(url.lastPathComponent)
            }
        }

        switch operation {
        case let .newFile(name, directory):
            let url = try destination(name, in: directory)
            try requireVacant(url)
            try Data().write(to: url, options: .withoutOverwriting)
            return url
        case let .newFolder(name, directory):
            let url = try destination(name, in: directory)
            try requireVacant(url)
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        case let .rename(source, name):
            try validateItem(source)
            let url = try destination(name, in: source.deletingLastPathComponent())
            if url.path == source.path { return source }
            // On case-insensitive volumes a casing-only rename sees the same entry.
            let siblings = try files.contentsOfDirectory(atPath: source.deletingLastPathComponent().path)
            let caseOnly = source.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
                && !siblings.contains(name)
            if !caseOnly { try requireVacant(url) }
            try files.moveItem(at: source, to: url)
            return url
        case let .duplicate(source, name):
            try validateItem(source)
            let directory = source.deletingLastPathComponent()
            let url = try destination(name, in: directory)
            try requireVacant(url)
            // Publish a directory copy only after its complete contents have been copied.
            let staging = directory.appendingPathComponent(".liteedit-copy-\(UUID().uuidString)")
            defer { try? files.removeItem(at: staging) }
            try files.copyItem(at: source, to: staging)
            try files.moveItem(at: staging, to: url)
            return url
        case let .trash(source):
            try validateItem(source)
            var trashURL: NSURL?
            try files.trashItem(at: source, resultingItemURL: &trashURL)
            return (trashURL as URL?) ?? source
        }
    }
}
