import Foundation
import LiteEditCore
import LiteEditGit

/// Keeps one worktree snapshot per visible document and one watcher per repository.
@MainActor
package final class GitViewportChanges {
    package struct Key: Hashable, Sendable {
        package let id: DocumentID
        package let revision: Int
        package let url: URL
    }

    private struct Request: Sendable {
        let key: Key
        let saved: String
    }

    private var requests: [Key: Request] = [:]
    private var markers: [Key: [LineChangeMarker]] = [:]
    private var repositories: [URL: GitRepository] = [:]
    private var watchers: [URL: GitWatcher] = [:]
    private var task: Task<Void, Never>?
    package var onSnapshot: ((Key, [LineChangeMarker]) -> Void)?
    var sharedWatchRoot: URL? {
        didSet {
            if let sharedWatchRoot { watchers.removeValue(forKey: sharedWatchRoot)?.stop() }
        }
    }

    deinit { task?.cancel() }

    package func update(_ documents: [Document], force: Bool = false) {
        var updated: [Key: Request] = [:]
        for document in documents {
            guard !document.isModified, let url = document.fileURL else { continue }
            let key = Key(id: document.id, revision: document.revision, url: url)
            updated[key] = Request(key: key, saved: document.savedContent)
        }
        let sameDocuments = updated.count == requests.count && updated.keys.allSatisfy { requests[$0] != nil }
        requests = updated
        markers = markers.filter { updated[$0.key] != nil }
        if !sameDocuments || force { scheduleRefresh(force: force) }
        if !markers.isEmpty {
            // Pane controllers finish binding during the same layout event.
            Task { [weak self] in self?.publish() }
        }
    }

    private func publish() {
        for (key, snapshot) in markers { onSnapshot?(key, snapshot) }
    }

    private func scheduleRefresh(force: Bool) {
        task?.cancel()
        guard !requests.isEmpty else {
            task = nil
            repositories.removeAll()
            watchers.removeAll()
            return
        }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            await self?.refresh(force: force)
        }
    }

    private func refresh(force: Bool) async {
        var visited: Set<URL> = []
        var directories: Set<URL> = []
        for request in requests.values {
            let key = request.key
            let directory = key.url.deletingLastPathComponent()
            directories.insert(directory)
            let existing = repositories[directory]
            let repository: GitRepository?
            if let existing {
                repository = existing
            } else {
                repository = try? await GitRepository.discover(at: directory)
                guard !Task.isCancelled else { return }
                repositories[directory] = repository
            }
            guard let repository else {
                markers[key] = []
                continue
            }
            visited.insert(repository.root)
            if watchers[repository.root] == nil, repository.root != sharedWatchRoot {
                let watcher = await Self.watch(repository) { [weak self] in
                    Task { @MainActor [weak self] in self?.scheduleRefresh(force: true) }
                }
                guard !Task.isCancelled else { watcher?.stop(); return }
                if repository.root == sharedWatchRoot { watcher?.stop() }
                else { watchers[repository.root] = watcher }
            }
            if force || markers[key] == nil {
                let result = await Self.load(request, repository: repository)
                guard !Task.isCancelled, requests[key] != nil else { return }
                markers[key] = result
            }
        }
        repositories = repositories.filter { directories.contains($0.key) }
        watchers = watchers.filter { visited.contains($0.key) }
        publish()
    }

    private nonisolated static func watch(_ repository: GitRepository, onChange: @escaping @Sendable () -> Void)
        async -> GitWatcher? {
        try? GitWatcher(repository: repository, onChange: onChange)
    }

    private nonisolated static func load(_ request: Request, repository: GitRepository) async -> [LineChangeMarker] {
        guard let path = repository.relativePath(for: request.key.url),
              let diff = try? await repository.worktreeDiff(for: path, context: 0), !diff.isEmpty,
              let disk = try? Data(contentsOf: request.key.url, options: .mappedIfSafe),
              disk.elementsEqual(request.saved.utf8) ||
                  (disk.starts(with: [239, 187, 191]) && disk.dropFirst(3).elementsEqual(request.saved.utf8)) else {
            return []
        }
        return diff.filter { $0.newPath == path }.flatMap(\.lineChanges)
    }
}
