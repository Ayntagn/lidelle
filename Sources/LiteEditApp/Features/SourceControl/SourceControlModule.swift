import AppKit
import LiteEditCore
import LiteEditGit

@MainActor
final class SourceControlModule: EditorModule {
    static let panel = SidebarPanel.sourceControl
    let id = SourceControlModule.panel.id.rawValue

    static let actions: [CommandDescriptor] = [
        CommandDescriptor(id: .gitRefresh, title: "Refresh Source Control", category: "Git"),
        CommandDescriptor(id: .gitAllChanges, title: "Show All Uncommitted Changes", category: "Git", keywords: ["diff"]),
        CommandDescriptor(id: .gitNextChangedFile, title: "Next Changed File", category: "Git", keywords: ["diff", "review"]),
        CommandDescriptor(id: .gitPreviousChangedFile, title: "Previous Changed File", category: "Git", keywords: ["diff", "review"]),
        CommandDescriptor(id: .gitStageAll, title: "Stage All", category: "Git", keywords: ["add"]),
        CommandDescriptor(id: .gitUnstageAll, title: "Unstage All", category: "Git", keywords: ["reset"]),
        CommandDescriptor(id: .gitCommit, title: "Commit…", category: "Git"),
        CommandDescriptor(id: .gitSwitchBranch, title: "Git: Switch Branch…", category: "Git", keywords: ["checkout", "create branch"]),
        CommandDescriptor(id: .gitStashChanges, title: "Git: Stash Changes…", category: "Git", keywords: ["stash", "shelve"]),
        CommandDescriptor(id: .gitPopLatestStash, title: "Git: Pop Latest Stash", category: "Git", keywords: ["stash", "apply"]),
        CommandDescriptor(id: .gitViewStashes, title: "Git: View Stashes", category: "Git", keywords: ["stash", "shelve"]),
    ]

    private enum DiffSelection: Equatable, Sendable {
        case all
        case worktree(URL)
        case file(path: String, staged: Bool)
        case commit(hash: String, fileURL: URL?)
        case stash(GitStashEntry)

        var followsWorktree: Bool {
            switch self {
            case .all, .file, .worktree: return true
            case .commit, .stash: return false
            }
        }

        var isIndependent: Bool {
            if case .worktree = self { return true }
            return !followsWorktree
        }

        var title: String {
            switch self {
            case .all: return L10n.text("All Uncommitted Changes")
            case let .worktree(url): return url.lastPathComponent
            case let .file(path, _): return path
            case let .commit(hash, _): return L10n.format("Commit %@", String(hash.prefix(8)))
            case let .stash(entry): return L10n.format("%@ · %@", entry.ref, entry.previewTitle)
            }
        }

        var scope: String {
            switch self {
            case .all: return L10n.text("Staged / Unstaged")
            case .worktree: return L10n.text("Unstaged")
            case let .file(_, staged): return staged ? L10n.text("Staged") : L10n.text("Unstaged")
            case .commit: return L10n.text("Commit")
            case .stash: return L10n.text("Stash")
            }
        }

        func load(from repository: GitRepository?, status: GitStatus?) async throws -> [DiffSection] {
            let conflicts = Set((status?.entries ?? []).filter { $0.kind == .unmerged }.map(\.path))
            func sections(_ files: [GitFileDiff], staged: Bool) -> [DiffSection] {
                files.map { file in
                    let conflict = conflicts.contains(file.newPath ?? file.oldPath ?? "")
                    return DiffSection(file: file, staged: staged, canApplyHunks: !conflict)
                }
            }

            switch self {
            case let .worktree(url):
                let repo = try await SourceControlModule.repository(containing: url)
                guard let path = repo.relativePath(for: url) else { return [] }
                return try await repo.worktreeDiff(for: path).map {
                    DiffSection(file: $0, staged: false, canApplyHunks: false)
                }
            case let .file(path, staged):
                guard let repository, let entry = status?.entries.first(where: { $0.path == path }) else { return [] }
                return sections(try await repository.diff(for: entry, staged: staged), staged: staged)
            case .all:
                guard let repository, let status else { return [] }
                async let staged = repository.diff(staged: true)
                async let unstaged = repository.diff(staged: false)
                async let untracked = Self.previewUntracked(
                    status.entries.filter { $0.kind == .untracked }, in: repository)
                var result = try await sections(staged, staged: true)
                result += try await sections(unstaged, staged: false)
                result += try await sections(untracked, staged: false)
                return result
            case let .commit(hash, fileURL):
                let commitRepository: GitRepository
                if let fileURL {
                    commitRepository = try await SourceControlModule.repository(containing: fileURL)
                } else if let repository {
                    commitRepository = repository
                } else {
                    return []
                }
                let files = try await commitRepository.commitDiff(hash: hash)
                return files.map { DiffSection(file: $0, staged: false, canApplyHunks: false) }
            case let .stash(entry):
                guard let repository else { return [] }
                // Stash indices can shift independently of a displayed preview.
                return try await repository.stashDiff(ref: entry.oid).map {
                    DiffSection(file: $0, staged: false, canApplyHunks: false)
                }
            }
        }

        private static func previewUntracked(_ entries: [GitStatusEntry], in repository: GitRepository) async throws -> [GitFileDiff] {
            try await withThrowingTaskGroup(of: (Int, [GitFileDiff]).self) { group in
                var results = [[GitFileDiff]](repeating: [], count: entries.count)
                let indices = entries.indices
                var next = 0
                // Git's no-index diff accepts one file pair. Bound the number of child processes.
                for index in indices.prefix(4) {
                    group.addTask { (index, try await repository.untrackedDiff(for: entries[index])) }
                    next += 1
                }
                while let (index, files) = try await group.next() {
                    results[index] = files
                    if indices.contains(next) {
                        let pending = next
                        group.addTask { (pending, try await repository.untrackedDiff(for: entries[pending])) }
                        next += 1
                    }
                }
                return results.flatMap { $0 }
            }
        }
    }

    private let presentDiff: (String, DiffViewerViewController) -> Void
    private let dismissDiff: (DiffViewerViewController) -> Void
    private let toggleBlame: () -> Void
    private let presentBranchPicker: (QuickOpenPanel.Source) -> Void
    private let reportBranchIssue: (Error) -> Void
    private var context: ModuleContext?
    private var subscription: EventBus.Token?
    private var controller: SourceControlViewController?
    private var diffViewer: DiffViewerViewController?
    private var selection: DiffSelection?
    private let refreshGutter: () -> Void
    private let updateBranch: (URL, String?) -> Void
    private var repositoryDirectory: URL?
    private var repository: GitRepository?
    private var status: GitStatus?
    private var watcher: GitWatcher?
    private var workspaceGeneration = UUID()
    private var discoveryTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var diffTask: Task<Void, Never>?
    private var branchTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var refreshRequested = false
    private var mutatingRoots: Set<URL> = []
    private var mutationInProgress: Bool { repository.map { mutatingRoots.contains($0.root) } ?? false }
    private var failure: Error?

    init(presentDiff: @escaping (String, DiffViewerViewController) -> Void,
         dismissDiff: @escaping (DiffViewerViewController) -> Void,
         toggleBlame: @escaping () -> Void = {}, refreshGutter: @escaping () -> Void = {},
         updateBranch: @escaping (URL, String?) -> Void = { _, _ in },
         presentBranchPicker: @escaping (QuickOpenPanel.Source) -> Void = { _ in },
         reportBranchIssue: @escaping (Error) -> Void = { _ in }) {
        self.presentDiff = presentDiff
        self.dismissDiff = dismissDiff
        self.toggleBlame = toggleBlame
        self.refreshGutter = refreshGutter
        self.updateBranch = updateBranch
        self.presentBranchPicker = presentBranchPicker
        self.reportBranchIssue = reportBranchIssue
    }

    func activate(context: ModuleContext) async throws {
        self.context = context
        let controller = SourceControlViewController()
        self.controller = controller
        controller.onRefresh = { [weak self] in self?.manualRefresh() }
        controller.onAllChanges = { [weak self] in self?.showDiff(.all) }
        controller.onStageAll = { [weak self] in self?.stageAll() }
        controller.onUnstageAll = { [weak self] in self?.unstageAll() }
        controller.onFile = { [weak self] entry, staged in self?.showDiff(.file(path: entry.path, staged: staged)) }
        controller.onFileAction = { [weak self] entry, staged in
            self?.mutate { repository in
                if staged { try await repository.unstage(entry) }
                else { try await repository.stage(entry) }
            }
        }
        controller.onCommit = { [weak self] message in
            self?.mutate(clearCommitMessage: true) { try await $0.commit(message: message) }
        }
        controller.onBranches = { [weak self] in self?.loadBranches() }
        controller.onHistory = { [weak self] visible in
            if visible {
                self?.refreshHistory()
            } else {
                self?.historyTask?.cancel()
                self?.historyTask = nil
            }
        }
        controller.onCommitSelected = { [weak self] commit in self?.showCommitDiff(hash: commit.hash) }
        controller.onBlame = toggleBlame
        controller.onStash = { [weak self] message, includeUntracked in
            self?.mutate(diskEvent: .repositoryWorktreeChanged) {
                try await $0.createStash(message: message, includeUntracked: includeUntracked)
            }
        }
        controller.onStashSelected = { [weak self] entry in self?.showDiff(.stash(entry)) }
        controller.onStashAction = { [weak self] action, entry in
            self?.runStashAction(action, entry: entry)
        }
        context.panels.register(PanelDescriptor(id: Self.panel.id, placement: .sidebar,
                                               title: Self.panel.title, icon: Self.panel.symbol) {
            controller
        })
        subscription = context.events.subscribe { [weak self] event in
            switch event {
            case .workspaceOpened, .activeDocumentChanged: self?.updateRepositoryContext()
            case .documentSaved, .documentFileURLChanged:
                self?.updateRepositoryContext()
                self?.requestRefresh()
            default: break
            }
        }
        updateRepositoryContext()
    }

    func runWhenReady(_ id: CommandID) {
        guard id != .gitRefresh, status == nil else {
            run(id)
            return
        }
        let generation = workspaceGeneration
        Task { [weak self] in
            await self?.discoveryTask?.value
            await self?.refreshTask?.value
            guard let self, self.workspaceGeneration == generation, self.status != nil else { return }
            self.run(id)
        }
    }

    func deactivate() {
        if let subscription { context?.events.unsubscribe(subscription) }
        context?.panels.unregister(Self.panel.id)
        stopWorkspace()
        controller = nil
        subscription = nil
        context = nil
    }

    func blame(fileURL: URL, contents: String? = nil) async throws -> [GitBlameLine] {
        let repository = try await Self.repository(containing: fileURL)
        guard let path = repository.relativePath(for: fileURL) else {
            throw GitError.malformedOutput(L10n.text("The file is outside this Git repository."))
        }
        return try await repository.blame(path: path, contents: contents)
    }

    func showWorktreeDiff(for url: URL) {
        if let path = repository?.relativePath(for: url), status?.entries.contains(where: { $0.path == path }) == true {
            showDiff(.file(path: path, staged: false))
        } else {
            showDiff(.worktree(url))
        }
    }

    func showCommitDiff(hash: String, fileURL: URL? = nil) {
        guard repository != nil || fileURL != nil else { return }
        showDiff(.commit(hash: hash, fileURL: fileURL))
    }

    private nonisolated static func repository(containing fileURL: URL) async throws -> GitRepository {
        let directory = fileURL.deletingLastPathComponent()
        guard let repository = try await GitRepository.discover(at: directory) else {
            throw GitError.malformedOutput(L10n.text("The file is outside a Git repository."))
        }
        return repository
    }

    private func run(_ id: CommandID) {
        switch id {
        case .gitRefresh: manualRefresh()
        case .gitAllChanges: showDiff(.all)
        case .gitNextChangedFile, .gitPreviousChangedFile:
            if selection != .all { showDiff(.all) }
            diffViewer?.navigateChangedFile(forward: id == .gitNextChangedFile)
        case .gitStageAll: stageAll()
        case .gitUnstageAll: unstageAll()
        case .gitCommit: controller?.submitCommit()
        case .gitSwitchBranch: loadBranches()
        case .gitStashChanges: controller?.promptToCreateStash()
        case .gitPopLatestStash:
            mutate(diskEvent: .repositoryWorktreeChanged) { try await $0.popStash(ref: "stash") }
        case .gitViewStashes: controller?.revealStashes()
        default: break
        }
    }

    private func stopWorkspace() {
        workspaceGeneration = UUID()
        discoveryTask?.cancel()
        discoveryTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        branchTask?.cancel()
        branchTask = nil
        historyTask?.cancel()
        historyTask = nil
        watcher?.stop()
        watcher = nil
        repository = nil
        repositoryDirectory = nil
        status = nil
        failure = nil
        refreshRequested = false
        controller?.setBusy(false)
        closeDiff()
    }

    private var currentRepositoryDirectory: URL? {
        context?.workspace.rootURL ?? context?.documents.activeDocument?.fileURL?.deletingLastPathComponent()
    }

    private func updateRepositoryContext() {
        let directory = currentRepositoryDirectory
        if directory != repositoryDirectory { openWorkspace(directory) }
    }

    private func openWorkspace(_ url: URL?) {
        stopWorkspace()
        repositoryDirectory = url
        guard let url else {
            controller?.reset(hint: L10n.text("Open a folder or a file to use Source Control."))
            return
        }
        controller?.clearMessage()
        controller?.reset(hint: L10n.text("Detecting Git repository…"))
        let generation = workspaceGeneration
        discoveryTask = Task { [weak self] in
            do {
                let repository = try await GitRepository.discover(at: url)
                try Task.checkCancellation()
                guard let self, self.workspaceGeneration == generation else { return }
                guard let repository else {
                    self.discoveryTask = nil
                    self.updateBranch(url, nil)
                    self.controller?.reset(hint: L10n.text("This folder is outside a Git repository."))
                    return
                }
                do {
                    let watcher = try await Self.startWatcher(for: repository) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard self?.workspaceGeneration == generation else { return }
                            self?.requestRefresh()
                        }
                    }
                    guard !Task.isCancelled, self.workspaceGeneration == generation else {
                        watcher.stop()
                        return
                    }
                    self.watcher = watcher
                } catch {
                    guard !Task.isCancelled, self.workspaceGeneration == generation else { return }
                    self.failure = error
                }
                self.repository = repository
                self.controller?.setBusy(self.mutationInProgress)
                self.discoveryTask = nil
                self.requestRefresh()
            } catch {
                guard !Task.isCancelled, let self, self.workspaceGeneration == generation else { return }
                self.discoveryTask = nil
                self.controller?.showError(error)
                self.controller?.showHistoryMessage(LocalizedIssue.message(error))
            }
        }
    }

    private nonisolated static func startWatcher(for repository: GitRepository,
                                                onChange: @escaping @Sendable () -> Void) async throws -> GitWatcher {
        try GitWatcher(repository: repository, onChange: onChange)
    }

    private func manualRefresh() {
        guard !mutationInProgress else { return }
        refreshGutter()
        failure = nil
        if repository != nil {
            requestRefresh()
        } else if discoveryTask == nil {
            openWorkspace(currentRepositoryDirectory)
        }
    }

    private func requestRefresh() {
        guard let repository, let directory = repositoryDirectory else { return }
        guard !mutationInProgress, refreshTask == nil else {
            refreshRequested = true
            return
        }
        let generation = workspaceGeneration
        refreshRequested = false
        refreshTask = Task { [weak self] in
            do {
                async let stashList = repository.listStashes()
                let status = try await repository.status()
                let stashes: [GitStashEntry]
                let stashError: Error?
                do {
                    stashes = try await stashList
                    stashError = nil
                } catch {
                    stashes = []
                    stashError = error
                }
                try Task.checkCancellation()
                guard let self, self.workspaceGeneration == generation else { return }
                self.status = status
                self.updateBranch(directory, status.branch.isDetached ? L10n.text("Detached HEAD") : (status.branch.head ?? "HEAD"))
                self.controller?.show(status, stashes: stashes)
                if let failure = self.failure ?? stashError { self.controller?.showError(failure) }
                if self.selection?.followsWorktree == true { self.refreshDiff() }
                self.refreshHistory()
            } catch {
                guard !Task.isCancelled, self?.workspaceGeneration == generation else { return }
                self?.controller?.showError(error)
                self?.refreshHistory()
            }
            guard let self, self.workspaceGeneration == generation, !Task.isCancelled else { return }
            self.refreshTask = nil
            if self.refreshRequested { self.requestRefresh() }
        }
    }

    private func stageAll() { mutate { try await $0.stageAll() } }
    private func unstageAll() { mutate { try await $0.unstageAll() } }

    private func runStashAction(_ action: SourceControlViewController.StashAction, entry: GitStashEntry) {
        switch action {
        case .apply:
            mutate(diskEvent: .repositoryWorktreeChanged) { try await $0.applyStash(ref: entry.oid) }
        case .pop:
            mutate(diskEvent: .repositoryWorktreeChanged) { try await $0.popStash(ref: entry.ref, expectedOID: entry.oid) }
        case .drop:
            mutate { try await $0.dropStash(ref: entry.ref, expectedOID: entry.oid) }
        }
    }

    private func mutate(clearCommitMessage: Bool = false, diskEvent: EditorEvent? = nil,
                        operation: @escaping @Sendable (GitRepository) async throws -> Void) {
        guard let repository, !mutationInProgress else { return }
        mutatingRoots.insert(repository.root)
        failure = nil
        refreshTask?.cancel()
        refreshTask = nil
        let managingDiff = selection?.isIndependent == false
        if managingDiff { diffTask?.cancel() }
        controller?.setBusy(true)
        if managingDiff {
            diffViewer?.beginReload()
            diffViewer?.setBusy(true)
        }
        let generation = workspaceGeneration
        let context = self.context
        Task { [weak self] in
            do {
                if let diskEvent, let context {
                    try await context.documents.performDiskChange(in: repository.root) { try await operation(repository) }
                    if self?.workspaceGeneration == generation { context.events.emit(diskEvent) }
                } else {
                    try await operation(repository)
                }
                guard let self, self.workspaceGeneration == generation else { return }
                if clearCommitMessage {
                    self.controller?.clearMessage()
                    context?.events.emit(.repositoryCommitted)
                }
            } catch {
                if let self, self.workspaceGeneration == generation {
                    // Apply/pop may change some files even when Git reports a merge conflict.
                    if diskEvent == .repositoryWorktreeChanged { context?.events.emit(.repositoryWorktreeChanged) }
                    self.failure = error
                    self.controller?.showError(error)
                    if diskEvent == .repositoryCheckout { self.reportBranchIssue(error) }
                    if self.selection?.isIndependent == false { self.diffViewer?.showError(error) }
                }
            }
            guard let self else { return }
            self.mutatingRoots.remove(repository.root)
            guard self.repository?.root == repository.root else { return }
            self.controller?.setBusy(false)
            self.diffViewer?.setBusy(false)
            self.refreshGutter()
            self.requestRefresh()
        }
    }

    private func loadBranches() {
        guard let repository, !mutationInProgress, branchTask == nil else { return }
        let generation = workspaceGeneration
        branchTask = Task { [weak self] in
            defer {
                if self?.workspaceGeneration == generation { self?.branchTask = nil }
            }
            do {
                let branches = try await repository.branchesForCheckout()
                guard !Task.isCancelled, let self, self.workspaceGeneration == generation,
                      !self.mutationInProgress else { return }
                self.presentBranchPicker(GitBranchPicker.source(branches: branches) { [weak self] selection in
                    guard let self, self.workspaceGeneration == generation else { return }
                    switch selection {
                    case let .existing(branch):
                        self.mutate(diskEvent: .repositoryCheckout) { try await $0.checkout(branch) }
                    case let .create(name):
                        self.mutate(diskEvent: .repositoryCheckout) { try await $0.createBranch(name: name) }
                    }
                })
            } catch {
                guard !Task.isCancelled, self?.workspaceGeneration == generation else { return }
                self?.controller?.showError(error)
                self?.reportBranchIssue(error)
            }
        }
    }

    private func refreshHistory() {
        guard let repository, controller?.historyVisible == true else { return }
        historyTask?.cancel()
        let generation = workspaceGeneration
        historyTask = Task { [weak self] in
            do {
                let commits = try await repository.history()
                let graph = await Task.detached { GitCommitGraphLayout(commits: commits) }.value
                try Task.checkCancellation()
                guard let self, self.workspaceGeneration == generation else { return }
                self.controller?.showHistory(graph)
            } catch {
                guard !Task.isCancelled, self?.workspaceGeneration == generation else { return }
                self?.controller?.showHistoryMessage(LocalizedIssue.message(error))
            }
        }
    }

    private func showDiff(_ selection: DiffSelection) {
        guard repository != nil || selection.isIndependent else { return }
        let viewer = diffViewer ?? DiffViewerViewController()
        viewer.onClose = { [weak self] in self?.closeDiff() }
        viewer.onHunkAction = { [weak self] section, hunk in
            self?.mutate { repository in
                if section.staged { try await repository.unstageHunk(hunk, filePath: section.path) }
                else { try await repository.stageHunk(hunk, filePath: section.path) }
            }
        }
        viewer.onLineAction = { [weak self] section, hunk, indices in
            self?.mutate { repository in
                if section.staged { try await repository.unstageLines(indices, in: hunk, filePath: section.path) }
                else { try await repository.stageLines(indices, in: hunk, filePath: section.path) }
            }
        }
        if self.selection != selection {
            viewer.setSelection(title: selection.title, scope: selection.scope, readOnly: selection.isIndependent,
                                allowsReview: selection == .all)
        }
        self.selection = selection
        diffViewer = viewer
        viewer.setBusy(mutationInProgress && !selection.isIndependent)
        presentDiff(selection.title, viewer)
        refreshDiff()
    }

    private func refreshDiff() {
        guard let selection, let viewer = diffViewer, selection.isIndependent || (status != nil && !mutationInProgress) else {
            return
        }
        let repository = self.repository
        let status = self.status
        diffTask?.cancel()
        viewer.beginReload()
        diffTask = Task { [weak viewer, weak self] in
            do {
                let sections = try await selection.load(from: repository, status: status)
                try Task.checkCancellation()
                viewer?.show(sections: sections)
                if !selection.isIndependent, let failure = self?.failure { viewer?.showError(failure) }
            } catch {
                guard !Task.isCancelled else { return }
                viewer?.showError(error)
            }
        }
    }

    private func closeDiff() {
        diffTask?.cancel()
        diffTask = nil
        selection = nil
        guard let viewer = diffViewer else { return }
        diffViewer = nil
        viewer.cancelRender()
        dismissDiff(viewer)
    }
}

extension CommandID {
    static let gitRefresh = CommandID("git.refresh")
    static let gitAllChanges = CommandID("git.allChanges")
    static let gitNextChangedFile = CommandID("git.nextChangedFile")
    static let gitPreviousChangedFile = CommandID("git.previousChangedFile")
    static let gitStageAll = CommandID("git.stageAll")
    static let gitUnstageAll = CommandID("git.unstageAll")
    static let gitCommit = CommandID("git.commit")
    static let gitSwitchBranch = CommandID("git.switchBranch")
    static let gitStashChanges = CommandID("git.stashChanges")
    static let gitPopLatestStash = CommandID("git.popLatestStash")
    static let gitViewStashes = CommandID("git.viewStashes")
}

extension GitStashEntry {
    var previewTitle: String {
        String(message.prefix { !$0.isNewline })
    }
}
