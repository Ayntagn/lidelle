import AppKit
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
package final class WorkspaceExplorerPlugin: ExplorerPlugin, SidebarDelegate {
    package static let pluginID = ModuleID.explorer.rawValue
    package var id: String { Self.pluginID }
    package var isWatchingWorkspace: Bool { watcher != nil }

    private weak var window: (any WorkspacePluginHost)?
    private var watcher: WorkspaceWatcher?
    private var sidebar: SidebarViewController?
    private var root: URL?

    private init(window: (any WorkspacePluginHost)?) {
        self.window = window
    }

    package static func descriptor(for window: any WorkspacePluginHost) -> PluginDescriptor {
        let commands = ExplorerCommand.allCases.map { command in
            commandDescriptor(command) { [weak window] in
                guard let window else { return false }
                return !command.needsItem && window.workspace.rootURL != nil && window.window?.attachedSheet == nil
            }
        }
        return PluginDescriptor(id: pluginID, title: "Explorer",
                                summary: "Browse, create, and organize workspace files.", keywords: ["explorer", "files"],
                                menuCommands: commands, triggers: [.sidebar(SidebarPanel.explorer.id)]) { [weak window] in
            return WorkspaceExplorerPlugin(window: window)
        }
    }

    package func activate(in host: any PluginHost) async throws {
        guard let window else { throw CancellationError() }
        let sidebar = SidebarViewController(workspace: host.workspace)
        self.sidebar = sidebar
        sidebar.sidebarDelegate = self
        sidebar.onNewUntitled = { [weak window] in window?.newDocument() }
        sidebar.onOperation = { [weak self] command, item in self?.runExplorerCommand(command, item: item) }

        let panel = SidebarPanel.explorer
        host.registerView(in: .sidebar(panel.id)) { sidebar }
        for command in ExplorerCommand.allCases {
            let descriptor = Self.commandDescriptor(command) { [weak self] in
                guard let self, let window = self.window, window.workspace.rootURL != nil,
                      window.window?.attachedSheet == nil else { return false }
                return !command.needsItem || self.selectedItem != nil
            }
            host.registerCommand(descriptor) { [weak self] in
                guard let self else { return }
                self.runExplorerCommand(command, item: self.selectedItem)
            }
        }
        host.onTeardown { [weak self] in self?.reset() }
        if let root = window.workspace.rootURL { updateWorkspace(root) }
    }

    package func deactivate() async { reset() }

    private func reset() {
        watcher = nil
        root = nil
        sidebar = nil
    }

    private var selectedItem: FileItem? {
        guard let sidebar, sidebar.isViewLoaded else { return nil }
        return sidebar.selectedItem
    }

    private static func commandDescriptor(_ command: ExplorerCommand, isEnabled: @escaping @MainActor @Sendable () -> Bool)
        -> CommandDescriptor {
        CommandDescriptor(id: command.id, title: command.paletteTitle, category: "Explorer",
                          shortcutDisplay: command.shortcut, isEnabled: isEnabled)
    }

    package func updateWorkspace(_ root: URL) {
        guard let window, let sidebar else { return }
        self.root = root
        watcher = nil
        _ = sidebar.view
        sidebar.openFolder(root)
        watcher = WorkspaceWatcher(root: root) { [weak window] changes in window?.applyWorkspaceChanges(changes) }
        if watcher == nil { window.logActivity(L10n.text("Could not watch the workspace for file changes.")) }
        if let url = window.documents.activeDocument?.fileURL { sidebar.revealFile(url) }
    }

    package func refresh(_ changes: WorkspacePathChanges) {
        guard root?.path == changes.root.path else { return }
        sidebar?.refresh(changes)
    }

    package func revealFile(_ url: URL) {
        guard let sidebar, sidebar.isViewLoaded else { return }
        sidebar.revealFile(url)
    }

    package func handleShortcut(_ event: NSEvent) -> Bool {
        guard let window, let outline = sidebar?.outlineView, window.window?.firstResponder === outline,
              let command = ExplorerCommand.keyBinding(for: event) else { return false }
        return window.commands.execute(command.id)
    }

    package func sidebarDidSelectFile(_ url: URL, inNewTab: Bool) {
        guard let window else { return }
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            window.openFolderDirect(url)
            return
        }
        do { _ = try window.openFileInPane(url, inNewTab: inNewTab) }
        catch { LocalizedIssue.alert(error).runModal() }
    }

    private func runExplorerCommand(_ command: ExplorerCommand, item: FileItem?) {
        guard sidebar != nil, let host = window, !host.isClosing,
              let root = host.workspace.rootURL, let window = host.window, window.attachedSheet == nil,
              !command.needsItem || item != nil else { return }
        let directory = item.map { $0.canExpand ? $0.url : $0.url.deletingLastPathComponent() } ?? root
        switch command {
        case .reveal:
            if let item { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        case .copyPath:
            if let item {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
        case .trash:
            if let item { applyOperation(.trash(item.url), reportingIn: window) }
        case .newFile, .newFolder, .rename, .duplicate:
            let name = NSTextField(string: item.flatMap { item in
                if command == .rename { return item.name }
                guard command == .duplicate else { return nil }
                let ext = item.isDirectory ? "" : item.url.pathExtension
                let stem = ext.isEmpty ? item.name : item.url.deletingPathExtension().lastPathComponent
                let prefix = L10n.format("%@ copy", stem)
                return ext.isEmpty ? prefix : prefix + "." + ext
            } ?? "")
            name.setAccessibilityLabel(L10n.text("Name"))
            name.placeholderString = L10n.text("Name")
            name.frame.size.width = 260
            let alert = NSAlert()
            alert.messageText = L10n.text(command.title)
            alert.accessoryView = name
            alert.addButton(withTitle: L10n.text("OK"))
            alert.addButton(withTitle: L10n.text("Cancel"))
            alert.window.initialFirstResponder = name
            alert.beginSheetModal(for: window) { [weak self, weak window] response in
                guard response == .alertFirstButtonReturn, let self, let window else { return }
                let value = name.stringValue
                let operation: WorkspaceFileOperation
                switch command {
                case .newFile: operation = .newFile(name: value, in: directory)
                case .newFolder: operation = .newFolder(name: value, in: directory)
                case .rename, .duplicate:
                    guard let item else { return }
                    operation = command == .rename ? .rename(item.url, name: value) : .duplicate(item.url, name: value)
                default: return
                }
                self.applyOperation(operation, reportingIn: window)
            }
        }
    }

    private func applyOperation(_ operation: WorkspaceFileOperation, reportingIn window: NSWindow) {
        do { _ = try applyOperation(operation) }
        catch { LocalizedIssue.alert(error).beginSheetModal(for: window) }
    }

    @discardableResult
    package func applyOperation(_ operation: WorkspaceFileOperation) throws -> URL {
        guard sidebar != nil, let window, !window.isClosing,
              let root = window.workspace.rootURL else { throw WorkspaceFileError.outsideWorkspace }
        let documents = window.documents
        switch operation {
        case let .rename(source, name):
            try documents.validateMove(from: source, to: source.deletingLastPathComponent().appendingPathComponent(name))
        case let .newFile(name, directory), let .newFolder(name, directory):
            try documents.validateDiskWrite(to: directory.appendingPathComponent(name))
        case let .duplicate(source, name):
            try documents.validateDiskWrite(to: source.deletingLastPathComponent().appendingPathComponent(name))
        case let .trash(source):
            try documents.validateDiskWrite(to: source)
        }
        let result = try window.workspace.perform(operation)
        var paths: Set<URL> = [result]
        switch operation {
        case let .rename(source, _):
            documents.relocateFiles(from: source, to: result)
            paths.insert(source)
        case let .trash(source):
            documents.markFilesTrashed(at: source)
            paths = [source]
        default: break
        }
        window.applyWorkspaceChanges(.init(root: root, entries: paths, documents: paths))
        if case .newFile = operation { _ = try window.openFileInPane(result, inNewTab: true) }
        if paths.contains(result) { revealFile(result) }
        return result
    }
}
