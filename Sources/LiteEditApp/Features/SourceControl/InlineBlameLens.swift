import Foundation
import LiteEditCore
import LiteEditGit

@MainActor
final class InlineBlameLens {
    struct Request: Equatable, Sendable {
        let document: Document
        let line: Int
        let range: NSRange

        static func == (lhs: Request, rhs: Request) -> Bool {
            lhs.document.id == rhs.document.id && lhs.document.fileURL == rhs.document.fileURL &&
                lhs.document.revision == rhs.document.revision &&
                lhs.document.savedRevision == rhs.document.savedRevision && lhs.line == rhs.line
        }
    }

    private let cache = GitInlineBlameCache()
    private var request: Request?
    private var repository: GitRepository?
    private var directory: URL?
    private var watcher: GitWatcher?
    private var task: Task<Void, Never>?
    private(set) var attribution: GitBlameLine?
    var onChange: ((Request?, GitBlameLine?) -> Void)?

    deinit { task?.cancel() }

    func update(_ request: Request?, force: Bool = false) {
        guard request != self.request || force && request != nil else { return }
        self.request = request
        task?.cancel()
        attribution = nil
        onChange?(request, nil)
        let directory = request?.document.fileURL?.deletingLastPathComponent()
        if self.directory != directory {
            self.directory = directory
            repository = nil
            watcher = nil
        }
        guard let request, let directory else { return }

        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(180))
                guard let self, let number = await Self.savedLine(request) else { return }
                try Task.checkCancellation()
                if self.repository == nil {
                    let repository = try await GitRepository.discover(at: directory)
                    try Task.checkCancellation()
                    guard let repository else { return }
                    let watcher = await Self.watch(repository) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.repository?.root == repository.root else { return }
                            self.update(self.request, force: true)
                        }
                    }
                    try Task.checkCancellation()
                    self.repository = repository
                    self.watcher = watcher
                }
                guard let repository = self.repository else { return }
                let result = try await self.cache.line(for: request.document, number: number, in: repository)
                guard !Task.isCancelled, self.request == request else { return }
                self.attribution = result
                self.onChange?(request, result)
            } catch {
                // Blame is optional chrome. The annotation stays hidden when Git
                // has no history for the selected file or line.
            }
        }
    }

    private nonisolated static func savedLine(_ request: Request) async -> Int? {
        GitInlineBlameCache.savedLine(in: request.document, range: request.range, line: request.line)
    }

    private nonisolated static func watch(_ repository: GitRepository, onChange: @escaping @Sendable () -> Void)
        async -> GitWatcher? {
        try? GitWatcher(repository: repository, onChange: onChange)
    }
}

extension CommandDescriptor {
    static let inlineBlameToggle = Self(id: .toggleInlineBlame, title: "Toggle Inline Git Blame", category: "Git")
    static let inlineBlameInspect = Self(id: .inspectInlineBlame, title: "Inspect Inline Blame Commit", category: "Git")
}

extension CommandID {
    static let toggleInlineBlame = Self("git.inlineBlame.toggle")
    static let inspectInlineBlame = Self("git.inlineBlame.inspect")
}
