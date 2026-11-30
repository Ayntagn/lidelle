import Foundation

package struct WorkspacePathChanges: Sendable {
    package let root: URL
    package let entries: Set<URL>
    package let documents: Set<URL>
    package let requiresRescan: Bool

    package init(root: URL, entries: Set<URL>, documents: Set<URL>, requiresRescan: Bool = false) {
        self.root = root.standardizedFileURL
        self.entries = Set(entries.filter { Self.accepts($0, in: root) }.map(\.standardizedFileURL))
        self.documents = Set(documents.filter { Self.accepts($0, in: root) }.map(\.standardizedFileURL))
        self.requiresRescan = requiresRescan
    }

    package var directories: Set<URL> {
        Set(entries.map { $0.path == root.path ? root : $0.deletingLastPathComponent() })
    }

    package nonisolated static func accepts(_ url: URL, in root: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        let base = root.standardizedFileURL.pathComponents
        return components.starts(with: base) && components.dropFirst(base.count).allSatisfy {
            !WorkspaceService.excludedNames.contains($0)
        }
    }
}
