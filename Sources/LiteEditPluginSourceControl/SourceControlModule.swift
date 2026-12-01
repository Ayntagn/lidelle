import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditGit

@MainActor
package final class SourceControlModule: EditorModule, SourceControlPlugin {
    package static let panel = SidebarPanel.sourceControl
    package let id = SourceControlModule.panel.id.rawValue

    package static let actions: [CommandDescriptor] = [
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

    package static func descriptor(for window: any WorkspacePluginHost) -> PluginDescriptor {
        var commands = actions + [.inlineBlameToggle, .inlineBlameInspect]
        commands.append(CommandDescriptor(id: .toggleGitBlame, title: "Git Blame", category: "Git"))
        return PluginDescriptor(id: panel.id.rawValue, title: panel.title,
                                summary: "Review Git changes, history, and blame.",
                                keywords: ["Git", "diff", "blame"], menuCommands: commands, triggers: [.sidebar(panel.id)],
                                commandAvailability: { [weak window] command in
            guard let window else { return false }
            switch command {
            case .gitSwitchBranch: return window.workspace.rootURL != nil || window.documents.activeDocument?.fileURL != nil
            case .inspectInlineBlame: return window.canInspectInlineBlame
            default: return true
            }
        }, commandDispatch: { [weak window] in window?.runGitCommand($0) }) { [weak window] in
            SourceControlModule(window: window)
        }
    }

    private struct GitDiffSection: Sendable {
        let file: GitFileDiff
        let staged: Bool
        let canApplyHunks: Bool
    }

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

        func load(from repository: GitRepository?, status: GitStatus?) async throws -> [GitDiffSection] {
            let conflicts = Set((status?.entries ?? []).filter { $0.kind == .unmerged }.map(\.path))
            func sections(_ files: [GitFileDiff], staged: Bool) -> [GitDiffSection] {
                files.map { file in
                    let conflict = conflicts.contains(file.newPath ?? file.oldPath ?? "")
                    return GitDiffSection(file: file, staged: staged, canApplyHunks: !conflict)
                }
            }

            switch self {
            case let .worktree(url):
                let repo = try await SourceControlModule.repository(containing: url)
                guard let path = repo.relativePath(for: url) else { return [] }
                return try await repo.worktreeDiff(for: path).map {
                    GitDiffSection(file: $0, staged: false, canApplyHunks: false)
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
                return files.map { GitDiffSection(file: $0, staged: false, canApplyHunks: false) }
            case let .stash(entry):
                guard let repository else { return [] }
                // Stash indices can shift independently of a displayed preview.
                return try await repository.stashDiff(ref: entry.oid).map {
                    GitDiffSection(file: $0, staged: false, canApplyHunks: false)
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
    private weak var windowHost: (any WorkspacePluginHost)?
    private var pluginHost: (any PluginHost)?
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
    private var blameTask: Task<Void, Never>?
    private var refreshRequested = false
    private var mutatingRoots: Set<URL> = []
    private var mutationInProgress: Bool { repository.map { mutatingRoots.contains($0.root) } ?? false }
    private var failure: Error?
    private var stashes: [GitStashEntry] = []
    private var stashFailure: Error?
    private let viewport = GitViewportChanges()
    private var paintedDocuments: Set<DocumentID> = []
    private let inlineBlame = InlineBlameLens()
    private weak var inlineBlameEditor: EditorViewController?
    private weak var blameEditor: EditorViewController?
    private var blameRequest: BlameRequest?
    package private(set) var gitBranchPicker: QuickOpenPanel?
    package private(set) var showsGitBlame = false

    private struct BlameRequest: Equatable {
        let pane: PaneID
        let document: DocumentID
        let revision: Int
        let url: URL
    }

    package init(presentDiff: @escaping (String, DiffViewerViewController) -> Void,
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

    private convenience init(window: (any WorkspacePluginHost)?) {
        self.init(presentDiff: { [weak window] title, viewer in window?.presentDiff(title, viewer: viewer) },
                  dismissDiff: { [weak window] viewer in window?.dismissDiff(viewer) })
        windowHost = window
    }

    package func activate(in host: any PluginHost) async throws {
        pluginHost = host
        try await activate(context: host.moduleContext)
    }

    package func activate(context: ModuleContext) async throws {
        self.context = context
        viewport.onSnapshot = { [weak self] key, markers in
            guard let self, let host = self.pluginHost,
                  let document = host.documents.document(id: key.id), document.fileURL == key.url,
                  !document.isModified,
                  host.publishDecorations(markers.map(PluginDecoration.lineChange),
                                          for: .init(documentID: key.id, revision: key.revision)) else { return }
            if markers.isEmpty { self.paintedDocuments.remove(key.id) }
            else { self.paintedDocuments.insert(key.id) }
        }
        inlineBlame.onChange = { [weak self] request, attribution in self?.displayInlineBlame(request, attribution) }
        let panel = PanelDescriptor(id: Self.panel.id, placement: .sidebar,
                                    title: Self.panel.title, icon: Self.panel.symbol) { [weak self] in
            guard let self else { return NSObject() }
            return self.makeController()
        }
        if let pluginHost {
            pluginHost.registerView(in: .sidebar(Self.panel.id), makeView: panel.makeView)
            pluginHost.subscribe { [weak self] in self?.handle($0) }
            pluginHost.onTeardown { [weak self] in self?.deactivate() }
        } else {
            context.panels.register(panel)
            subscription = context.events.subscribe { [weak self] in self?.handle($0) }
        }
        updateContext(force: false)
    }

    private func makeController() -> SourceControlViewController {
        if let controller { return controller }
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
        controller.canReviewCommit = { [weak self] in self?.windowHost?.canShowReviewWindow == true }
        controller.onReviewCommit = { [weak self] commit, source in
            self?.reviewCommit(hash: commit.hash, subtitle: commit.subject, from: source)
        }
        controller.onBlame = { [weak self] in
            guard let self else { return }
            if self.windowHost != nil { self.toggleGitBlame() }
            else { self.toggleBlame() }
        }
        controller.onStash = { [weak self] message, includeUntracked in
            self?.mutate(diskEvent: .repositoryWorktreeChanged) {
                try await $0.createStash(message: message, includeUntracked: includeUntracked)
            }
        }
        controller.onStashSelected = { [weak self] entry in self?.showDiff(.stash(entry)) }
        controller.onStashAction = { [weak self] action, entry in
            self?.runStashAction(action, entry: entry)
        }
        if let status {
            controller.show(status, stashes: stashes)
        } else if discoveryTask != nil {
            controller.reset(hint: L10n.text("Detecting Git repository…"))
        } else if repositoryDirectory != nil, repository == nil {
            controller.reset(hint: L10n.text("This folder is outside a Git repository."))
        }
        if let error = failure ?? stashFailure { controller.showError(error) }
        controller.setBusy(mutationInProgress)
        return controller
    }

    package func runWhenReady(_ id: CommandID, pickerIntent: FloatingPickerCoordinator.Intent? = nil) {
        guard id != .gitRefresh, status == nil else {
            perform(id, pickerIntent: pickerIntent)
            return
        }
        let generation = workspaceGeneration
        Task { [weak self] in
            await self?.discoveryTask?.value
            await self?.refreshTask?.value
            guard let self, self.workspaceGeneration == generation, self.status != nil else { return }
            self.perform(id, pickerIntent: pickerIntent)
        }
    }

    package func deactivate() {
        guard context != nil else { return }
        if let subscription { context?.events.unsubscribe(subscription) }
        if pluginHost == nil { context?.panels.unregister(Self.panel.id) }
        viewport.update([])
        paintedDocuments.removeAll()
        inlineBlame.update(nil)
        inlineBlameEditor = nil
        showsGitBlame = false
        clearBlame()
        stopWorkspace()
        controller = nil
        subscription = nil
        context = nil
        pluginHost = nil
        windowHost?.refreshCommands()
    }

    package func blame(fileURL: URL, contents: String? = nil) async throws -> [GitBlameLine] {
        let repository = try await Self.repository(containing: fileURL)
        guard let path = repository.relativePath(for: fileURL) else {
            throw GitError.malformedOutput(L10n.text("The file is outside this Git repository."))
        }
        return try await repository.blame(path: path, contents: contents)
    }

    package func showWorktreeDiff(for url: URL) {
        if let path = repository?.relativePath(for: url), status?.entries.contains(where: { $0.path == path }) == true {
            showDiff(.file(path: path, staged: false))
        } else {
            showDiff(.worktree(url))
        }
    }

    package func showCommitDiff(hash: String, fileURL: URL? = nil) {
        guard repository != nil || fileURL != nil else { return }
        showDiff(.commit(hash: hash, fileURL: fileURL))
    }

    package var canToggleGitBlame: Bool {
        guard let window = windowHost else { return false }
        return !window.isClosing && !window.showingDiff && window.documents.activeDocument?.fileURL != nil
    }

    package var canInspectInlineBlame: Bool { inlineBlame.attribution != nil }

    package func dismissPicker() { gitBranchPicker?.dismiss() }

    package func run(_ command: CommandID, pickerIntent: FloatingPickerCoordinator.Intent?) {
        guard let window = windowHost, !window.isClosing, window.window?.attachedSheet == nil else { return }
        switch command {
        case .toggleGitBlame: toggleGitBlame()
        case .toggleInlineBlame: window.settings.inlineBlameEnabled.toggle()
        case .inspectInlineBlame: inspectInlineBlame()
        case .gitSwitchBranch where gitBranchPicker?.isVisible == true: dismissPicker()
        default: runWhenReady(command, pickerIntent: pickerIntent)
        }
    }

    package func openGutterDiff(in paneID: PaneID, line: Int) {
        guard let window = windowHost, !window.isClosing,
              let id = window.editorLayout.activeDocumentID(in: paneID),
              let url = window.documents.document(id: id)?.fileURL else { return }
        guard window.canShowReviewWindow else {
            window.focusPane(paneID, moveResponder: false)
            showWorktreeDiff(for: url)
            return
        }
        window.showReview(.diff(title: L10n.text("Review Hunk"), subtitle: url.lastPathComponent) {
            let repository = try await Self.repository(containing: url)
            guard let path = repository.relativePath(for: url) else { throw GitDiffError.missingFilePath }
            let files = try await repository.worktreeDiff(for: path)
            let sections = files.compactMap { file -> DiffSection? in
                guard file.newPath == path else { return nil }
                let hunks = file.presentation.hunks.filter { hunk in
                    let start = max(1, hunk.newStart)
                    return line >= start && line - start < max(1, hunk.newCount)
                }
                guard !hunks.isEmpty else { return nil }
                return DiffSection(file: FileDiff(oldPath: file.oldPath, newPath: file.newPath, hunks: hunks))
            }
            guard !sections.isEmpty else { throw GitDiffError.invalidHunk }
            return ReviewDiffContent(sections: sections, jumpLocations: [path: Self.reviewLocation(url, line: line)])
        }, from: window.panes[paneID]?.view)
    }

    private func reviewCommit(hash: String, subtitle: String?, fileURL: URL? = nil, line: Int? = nil, from source: NSView?) {
        guard let window = windowHost, window.canShowReviewWindow else { return }
        let repository = self.repository
        let detail = [String(hash.prefix(8)), subtitle].compactMap { $0 }.joined(separator: " · ")
        window.showReview(.diff(title: L10n.text("Review Commit"), subtitle: detail) {
            let repo: GitRepository
            if let fileURL { repo = try await Self.repository(containing: fileURL) }
            else if let repository { repo = repository }
            else { throw GitDiffError.missingFilePath }
            let files = try await repo.commitDiff(hash: hash)
            let preferred = fileURL.flatMap(repo.relativePath(for:))
            let ordered = files.filter { $0.newPath == preferred && preferred != nil }
                + files.filter { $0.newPath != preferred || preferred == nil }
            var jumps: [String: ReviewLocation] = [:]
            for file in ordered {
                guard let path = file.newPath ?? file.oldPath else { continue }
                let url = repo.root.appendingPathComponent(path)
                let target = path == preferred ? line : nil
                let firstChange = file.hunks.first?.lines.first(where: { $0.kind == .addition })?.newLineNumber
                jumps[path] = Self.reviewLocation(url, line: target ?? firstChange ?? file.hunks.first?.newStart ?? 1)
            }
            return ReviewDiffContent(sections: ordered.map { DiffSection(file: $0.presentation) }, jumpLocations: jumps)
        }, from: source)
    }

    private static func reviewLocation(_ url: URL, line: Int) -> ReviewLocation {
        let position = NavigationPosition(line: max(1, line) - 1, character: 0)
        return ReviewLocation(url: url, range: NavigationRange(start: position, end: position))
    }

    package func updateContext(force: Bool) {
        updateRepositoryContext()
        updateViewport(force: force)
        refreshInlineBlame(line: nil, force: force)
        refreshBlame(force: force)
    }

    private func handle(_ event: EditorEvent) {
        switch event {
        case .workspaceOpened, .activeDocumentChanged, .paneFocusChanged, .paneLayoutChanged:
            updateContext(force: false)
        case let .documentSaved(id, _, _), let .documentFileURLChanged(id):
            clearViewportMarks(for: id)
            updateContext(force: true)
            requestRefresh()
        case let .documentContentChanged(id, _):
            updateViewport(force: false)
            if id == windowHost?.documents.activeDocumentID {
                refreshInlineBlame(line: nil, force: false)
                refreshBlame(after: .milliseconds(250))
            }
        case let .documentDiskStateChanged(id):
            if id == windowHost?.documents.activeDocumentID { refreshInlineBlame(line: nil, force: false) }
        case let .documentClosed(id):
            paintedDocuments.remove(id)
        case .repositoryCheckout, .repositoryCommitted, .repositoryWorktreeChanged:
            updateContext(force: true)
            requestRefresh()
            if event == .repositoryCheckout { windowHost?.logActivity(L10n.text("Git · Checked out revision")) }
            if event == .repositoryCommitted { windowHost?.logActivity(L10n.text("Git · Commit created")) }
        case .moduleSettingsChanged(.viewportAid(.gitGutterBars)):
            updateViewport(force: false)
        case .moduleSettingsChanged(.inlineBlame):
            refreshInlineBlame(line: nil, force: false)
        case .moduleSettingsChanged(.glassSurfaceMode):
            if let window = windowHost { gitBranchPicker?.surfaceMode = window.settings.glassSurfaceMode }
        default: break
        }
    }

    private var sharedWatchRoot: URL? { watcher == nil ? nil : repository?.root }

    private func updateViewport(force: Bool) {
        guard let window = windowHost else { return }
        guard window.settings.gitGutterBarsEnabled, window.settings.isEnabled(.sourceControl), !window.isClosing else {
            viewport.update([])
            for id in paintedDocuments { clearViewportMarks(for: id) }
            return
        }
        viewport.sharedWatchRoot = sharedWatchRoot
        let visible = window.panes.values.compactMap { pane -> Document? in
            guard !pane.showingDiff, let id = window.editorLayout.activeDocumentID(in: pane.id) else { return nil }
            return window.documents.document(id: id)
        }
        let eligible = Set(visible.filter { !$0.isModified && $0.fileURL != nil }.map(\.id))
        for id in paintedDocuments.subtracting(eligible) { clearViewportMarks(for: id) }
        viewport.update(visible, force: force)
    }

    private func clearViewportMarks(for id: DocumentID) {
        guard paintedDocuments.remove(id) != nil, let host = pluginHost,
              let document = host.documents.document(id: id) else { return }
        host.publishDecorations([], for: .init(document))
    }

    package func refreshInlineBlame(line: Int?, force: Bool) {
        guard let window = windowHost, window.settings.inlineBlameEnabled, !window.isClosing,
              !window.showsWelcome, !window.showingDiff, !window.showsMediaPreview,
              let document = window.documents.activeDocument, document.fileURL != nil,
              document.isContentLoaded, document.diskState == .current,
              !document.isAssetPlaceholder, !document.isStreaming else {
            inlineBlame.update(nil)
            inlineBlameEditor = nil
            return
        }
        let editor = window.activeEditor
        if let previous = inlineBlameEditor, previous !== editor {
            previous.clearInlineBlame()
            inlineBlame.update(nil)
        }
        inlineBlame.sharedWatchRoot = sharedWatchRoot
        inlineBlameEditor = editor
        let line = line ?? editor.inlineBlameCurrentLine
        guard let range = editor.inlineBlameRange(line: line), range.length > 0 else {
            inlineBlame.update(nil)
            return
        }
        inlineBlame.update(.init(document: document, line: line, range: range), force: force)
    }

    private func displayInlineBlame(_ request: InlineBlameLens.Request?, _ attribution: GitBlameLine?) {
        inlineBlameEditor?.clearInlineBlame()
        guard let window = windowHost else { return }
        window.refreshCommands()
        guard let request, let attribution, let editor = inlineBlameEditor, editor === window.activeEditor,
              let document = window.documents.activeDocument,
              document.id == request.document.id, document.revision == request.document.revision,
              document.savedRevision == request.document.savedRevision,
              document.fileURL == request.document.fileURL else { return }
        let date = attribution.timestamp.map {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = L10n.locale
            return formatter.localizedString(for: $0, relativeTo: Date())
        }
        let name = String(attribution.author.prefix(120))
        let author = date.map { L10n.format("%@, %@", name, $0) } ?? name
        let summary = attribution.summary.prefix(240)
        editor.setInlineBlame("\(author) · \(summary)", for: document.id, revision: document.revision, line: request.line,
                              menu: { [weak self] in
            guard self?.windowHost?.canShowReviewWindow == true else { return nil }
            let menu = NSMenu()
            menu.addItem(WorkspaceMenuItem(title: L10n.text("Review Commit")) { [weak self] in self?.reviewInlineBlame() })
            return menu
        }) {
            [weak self] in self?.reviewInlineBlame()
        }
    }

    private func inspectInlineBlame() {
        guard let attribution = inlineBlame.attribution,
              let url = windowHost?.documents.activeDocument?.fileURL else { return }
        showCommitDiff(hash: attribution.commitHash, fileURL: url)
    }

    func reviewInlineBlame() {
        guard let attribution = inlineBlame.attribution,
              let window = windowHost, let url = window.documents.activeDocument?.fileURL else { return }
        if window.canShowReviewWindow {
            reviewCommit(hash: attribution.commitHash, subtitle: attribution.summary, fileURL: url,
                         line: window.activeEditor.inlineBlameCurrentLine, from: window.activeEditor.view)
        } else {
            inspectInlineBlame()
        }
    }

    private func toggleGitBlame() {
        guard showsGitBlame || canToggleGitBlame else { return }
        showsGitBlame.toggle()
        windowHost?.refreshCommands()
        refreshBlame(reportFailure: showsGitBlame)
    }

    private func clearBlame() {
        blameTask?.cancel()
        blameTask = nil
        blameRequest = nil
        blameEditor?.setBlameAnnotations([:], visible: false)
        blameEditor = nil
    }

    private func refreshBlame(after delay: Duration = .zero, force: Bool = false, reportFailure: Bool = false) {
        guard let window = windowHost, showsGitBlame, !window.isClosing,
              !window.showingDiff, !window.showsMediaPreview,
              let document = window.documents.activeDocument, let url = document.fileURL else {
            clearBlame()
            return
        }
        let request = BlameRequest(pane: window.focusedPane.id, document: document.id, revision: document.revision, url: url)
        guard request != blameRequest || force || reportFailure else { return }
        clearBlame()
        blameRequest = request
        let editor = window.activeEditor
        blameEditor = editor
        editor.setBlameAnnotations([:], visible: true)
        blameTask = Task { [weak self, weak editor] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                guard let self else { return }
                let lines = try await self.blame(fileURL: url, contents: document.content)
                try Task.checkCancellation()
                guard self.blameRequest == request, let editor else { return }
                let byLine = Dictionary(lines.map { ($0.lineNumber, $0) }, uniquingKeysWith: { _, line in line })
                let labels = byLine.mapValues {
                    $0.isUncommitted ? "Uncommitted" : "\($0.shortHash) · \($0.author)"
                }
                editor.setBlameAnnotations(labels, visible: true) { [weak self] lineNumber in
                    guard let line = byLine[lineNumber], !line.isUncommitted else { return }
                    self?.showCommitDiff(hash: line.commitHash, fileURL: url)
                }
            } catch {
                guard !Task.isCancelled, let self, self.blameRequest == request else { return }
                self.clearBlame()
                if reportFailure {
                    self.showsGitBlame = false
                    self.windowHost?.refreshCommands()
                    self.showBranchIssue(error)
                }
            }
        }
    }

    private func showBranchPicker(_ source: QuickOpenPanel.Source, intent: FloatingPickerCoordinator.Intent?) {
        guard let host = windowHost else { presentBranchPicker(source); return }
        guard let window = host.window, !host.isClosing, let intent,
              host.floatingPickers.isCurrent(intent, in: window) else { return }
        let picker = QuickOpenPanel(relativeTo: window, source: source)
        picker.onDismiss = { [weak self, weak picker] _ in
            if self?.gitBranchPicker === picker { self?.gitBranchPicker = nil }
        }
        picker.surfaceMode = host.settings.glassSurfaceMode
        if host.floatingPickers.present(picker, in: window, intent: intent) { gitBranchPicker = picker }
    }

    private func showBranchIssue(_ error: Error) {
        guard let host = windowHost else { reportBranchIssue(error); return }
        guard let window = host.window, window.attachedSheet == nil, !host.isClosing else { return }
        GitIssue.alert(error).beginSheetModal(for: window)
    }

    private nonisolated static func repository(containing fileURL: URL) async throws -> GitRepository {
        let directory = fileURL.deletingLastPathComponent()
        guard let repository = try await GitRepository.discover(at: directory) else {
            throw GitError.malformedOutput(L10n.text("The file is outside a Git repository."))
        }
        return repository
    }

    private func perform(_ id: CommandID, pickerIntent: FloatingPickerCoordinator.Intent?) {
        switch id {
        case .gitRefresh: manualRefresh()
        case .gitAllChanges: showDiff(.all)
        case .gitNextChangedFile, .gitPreviousChangedFile:
            if selection != .all { showDiff(.all) }
            diffViewer?.navigateChangedFile(forward: id == .gitNextChangedFile)
        case .gitStageAll: stageAll()
        case .gitUnstageAll: unstageAll()
        case .gitCommit: controller?.submitCommit()
        case .gitSwitchBranch: loadBranches(intent: pickerIntent)
        case .gitStashChanges: controller?.promptToCreateStash()
        case .gitPopLatestStash:
            mutate(diskEvent: .repositoryWorktreeChanged) { try await $0.popStash(ref: "stash") }
        case .gitViewStashes: controller?.revealStashes()
        default: break
        }
    }

    private func stopWorkspace(nextDirectory: URL? = nil) {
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
        repositoryDirectory = nextDirectory
        status = nil
        failure = nil
        stashes = []
        stashFailure = nil
        refreshRequested = false
        windowHost?.updateBranch(nil)
        dismissPicker()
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
        stopWorkspace(nextDirectory: url)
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
                            self?.updateViewport(force: true)
                            self?.refreshInlineBlame(line: nil, force: true)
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
                self.updateViewport(force: true)
                self.refreshInlineBlame(line: nil, force: true)
                self.controller?.setBusy(self.mutationInProgress)
                self.discoveryTask = nil
                self.requestRefresh()
            } catch {
                guard !Task.isCancelled, let self, self.workspaceGeneration == generation else { return }
                self.discoveryTask = nil
                self.failure = error
                self.controller?.showError(error)
                self.controller?.showHistoryMessage(GitIssue.message(error))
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
        updateViewport(force: true)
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
                self.stashes = stashes
                self.stashFailure = stashError
                let branch = status.branch.isDetached ? L10n.text("Detached HEAD") : (status.branch.head ?? "HEAD")
                self.updateBranch(directory, branch)
                self.windowHost?.updateBranch(branch)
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

    private func emit(_ event: EditorEvent) {
        if let pluginHost { pluginHost.emit(event) }
        else { context?.events.emit(event) }
    }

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
                    if self?.workspaceGeneration == generation { self?.emit(diskEvent) }
                } else {
                    try await operation(repository)
                }
                guard let self, self.workspaceGeneration == generation else { return }
                if clearCommitMessage {
                    self.controller?.clearMessage()
                    self.emit(.repositoryCommitted)
                }
            } catch {
                if let self, self.workspaceGeneration == generation {
                    // Apply/pop may change some files even when Git reports a merge conflict.
                    if diskEvent == .repositoryWorktreeChanged { self.emit(.repositoryWorktreeChanged) }
                    self.failure = error
                    self.controller?.showError(error)
                    if diskEvent == .repositoryCheckout { self.showBranchIssue(error) }
                    if self.selection?.isIndependent == false { self.diffViewer?.showError(message: GitIssue.message(error)) }
                }
            }
            guard let self else { return }
            self.mutatingRoots.remove(repository.root)
            guard self.repository?.root == repository.root else { return }
            self.controller?.setBusy(false)
            self.diffViewer?.setBusy(false)
            self.refreshGutter()
            self.updateViewport(force: true)
            self.requestRefresh()
        }
    }

    private func loadBranches(intent requested: FloatingPickerCoordinator.Intent? = nil) {
        guard let repository, !mutationInProgress else { return }
        let intent: FloatingPickerCoordinator.Intent?
        if let host = windowHost {
            guard !host.isClosing, let window = host.window,
                  let current = requested ?? host.floatingPickers.begin(in: window),
                  host.floatingPickers.isCurrent(current, in: window) else { return }
            intent = current
        } else {
            guard branchTask == nil else { return }
            intent = nil
        }
        branchTask?.cancel()
        let generation = workspaceGeneration
        branchTask = Task { [weak self] in
            defer {
                if !Task.isCancelled, self?.workspaceGeneration == generation { self?.branchTask = nil }
            }
            do {
                let branches = try await repository.branchesForCheckout()
                guard !Task.isCancelled, let self, self.workspaceGeneration == generation,
                      !self.mutationInProgress else { return }
                self.showBranchPicker(GitBranchPicker.source(branches: branches) { [weak self] selection in
                    guard let self, self.workspaceGeneration == generation else { return }
                    switch selection {
                    case let .existing(branch):
                        self.mutate(diskEvent: .repositoryCheckout) { try await $0.checkout(branch) }
                    case let .create(name):
                        self.mutate(diskEvent: .repositoryCheckout) { try await $0.createBranch(name: name) }
                    }
                }, intent: intent)
            } catch {
                guard !Task.isCancelled, self?.workspaceGeneration == generation else { return }
                if let intent, let host = self?.windowHost {
                    guard !host.isClosing, let window = host.window,
                          host.floatingPickers.isCurrent(intent, in: window) else { return }
                }
                self?.controller?.showError(error)
                self?.showBranchIssue(error)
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
                self?.controller?.showHistoryMessage(GitIssue.message(error))
            }
        }
    }

    private func showDiff(_ selection: DiffSelection) {
        guard repository != nil || selection.isIndependent else { return }
        let viewer = diffViewer ?? DiffViewerViewController()
        viewer.onClose = { [weak self] in self?.closeDiff() }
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
                guard let self else { return }
                viewer?.show(sections: sections.map(self.makeDiffSection))
                if !selection.isIndependent, let failure = self.failure { viewer?.showError(message: GitIssue.message(failure)) }
            } catch {
                guard !Task.isCancelled else { return }
                viewer?.showError(message: GitIssue.message(error))
            }
        }
    }

    private func makeDiffSection(_ section: GitDiffSection) -> DiffSection {
        let file = section.file
        let presentation = file.presentation
        guard section.canApplyHunks, let path = file.newPath ?? file.oldPath else {
            return DiffSection(file: presentation, staged: section.staged)
        }
        return DiffSection(file: presentation, staged: section.staged) { [weak self] index, lines in
            guard let self, file.hunks.indices.contains(index) else { return }
            let hunk = file.hunks[index]
            self.mutate { repository in
                if let lines {
                    if section.staged { try await repository.unstageLines(lines, in: hunk, filePath: path) }
                    else { try await repository.stageLines(lines, in: hunk, filePath: path) }
                } else if section.staged {
                    try await repository.unstageHunk(hunk, filePath: path)
                } else {
                    try await repository.stageHunk(hunk, filePath: path)
                }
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



extension GitStashEntry {
    package var previewTitle: String {
        String(message.prefix { !$0.isNewline })
    }
}
