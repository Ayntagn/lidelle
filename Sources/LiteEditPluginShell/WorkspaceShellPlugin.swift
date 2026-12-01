import AppKit
import LiteEditCLIProtocol
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
package final class WorkspaceShellPlugin: ShellPlugin {
    package static let pluginID = ModuleID.shell.rawValue
    private static let handoff = CLIHandoff()
    private weak var window: (any WorkspacePluginHost)?
    private var sockets: [UUID: CLISocket] = [:]
    private var isActive = false
    package let attachments = CLIAttachments()

    package var id: String { Self.pluginID }
    package var hasActiveWaitStreams: Bool { !sockets.isEmpty }

    private init(window: (any WorkspacePluginHost)?) {
        self.window = window
    }

    private static func installCommand(for host: any WorkspacePluginHost) -> CommandDescriptor {
        CommandDescriptor(id: .installCLI, title: "Install 'lite' Command…", category: "App",
                          keywords: ["shell", "terminal", "PATH"], isEnabled: { [weak host] in
            guard let host else { return false }
            return !host.isClosing && host.window?.attachedSheet == nil
        })
    }

    package static func descriptor(for window: any WorkspacePluginHost) -> PluginDescriptor {
        PluginDescriptor(id: pluginID, title: "Shell Integration",
                         summary: "Open files and stream standard input with the lite command.",
                         keywords: ["terminal", "lite"],
                         menuCommands: [installCommand(for: window)],
                         triggers: [.uniformType("com.lidelle.app.handoff"),
                                    .uniformType("com.liteedit.app.handoff")]) { [weak window] in
            return WorkspaceShellPlugin(window: window)
        }
    }

    package func activate(in host: any PluginHost) async throws {
        guard let window else { throw CancellationError() }
        isActive = true
        host.registerCommand(Self.installCommand(for: window)) { [weak self] in self?.install() }
        host.onTeardown { [weak self] in self?.disconnect() }
    }

    package func deactivate() async { disconnect() }

    private func disconnect() {
        guard isActive else { return }
        isActive = false
        let inputFailure = window?.isClosing == false
            ? L10n.text("Shell Integration was disabled before standard input finished.")
            : L10n.text("Lidelle quit before standard input finished.")
        attachments.closeAll(inputFailure: inputFailure) { finishCLIInput($0, truncated: true) }
        for socket in sockets.values { socket.interrupt() }
        sockets.removeAll()
    }

    package func install() {
        guard isActive, let host = window, !host.isClosing,
              let window = host.window, window.attachedSheet == nil else { return }
        CLIInstaller.show(in: window)
    }

    package func accept(_ url: URL) { Self.handoff.accept(url, in: self) }

    package func reconcile(_ tree: EditorPaneTree) {
        attachments.reconcile(tree) { finishCLIInput($0, truncated: true) }
    }

    package func transfer(from original: EditorTabID, to survivor: EditorTabID) {
        attachments.transfer(from: original, to: survivor)
    }

    func track(_ socket: CLISocket, id: UUID) -> Bool {
        guard isActive, window != nil else { return false }
        sockets[id] = socket
        return true
    }

    package func openCLIRequest(_ request: CLIRequest) throws -> (tabs: Set<EditorTabID>, input: DocumentID?) {
        guard isActive, let window, request.isValid, !window.isClosing, window.window?.attachedSheet == nil else {
            throw CLIError(L10n.text("Finish the current dialog before opening files from lite."))
        }
        let documents = window.documents
        if request.stdin {
            window.setDiffVisible(false)
            let opened = documents.newDocument(streaming: true)
            window.focusEditorResponder()
            return (Set(window.editorLayout.focusedPane.activeTab.map { [$0.id] } ?? []), opened.id)
        }

        var tabs: Set<EditorTabID> = []
        for target in request.targets {
            let url = URL(fileURLWithPath: target.path)
            let values = try url.resolvingSymlinksInPath().resourceValues(
                forKeys: [.isReadableKey, .isRegularFileKey, .isDirectoryKey])
            guard values.isReadable == true,
                  target.directory ? values.isDirectory == true : values.isRegularFile == true else {
                throw CLIError(L10n.format("Cannot open %@. Check the path and its permissions.", target.path))
            }
            if target.directory {
                window.openFolderDirect(url)
                continue
            }
            if target.line != nil, !window.supportsTextLocation(at: url) {
                throw CLIError(L10n.format("A line location requires a text file: %@", url.path))
            }
            let origin = window.displayedLocation
            let opened = try window.openFileInPane(url, inNewTab: true)
            if let line = target.line {
                if opened.isAssetPlaceholder { try window.openEditableSource(at: url, document: opened) }
                let coordinates = TextCoordinateMap(documents.document(id: opened.id)?.content ?? opened.content)
                let offset = coordinates.utf16Offset(forOneBasedLine: line, column: target.column ?? 1)
                if window.activeEditor.selectUTF16Range(NSRange(location: coordinates.clampToCharacterBoundary(offset), length: 0)) {
                    window.recordJump(from: origin)
                }
            }
            if let tab = window.editorLayout.focusedPane.activeTab { tabs.insert(tab.id) }
        }
        window.focusEditorResponder()
        return (tabs, nil)
    }

    func beginCLIHandoff(_ request: CLIRequest, id: UUID, socket: CLISocket) throws
        -> (tabs: Set<EditorTabID>, input: DocumentID?) {
        guard isActive else { throw CancellationError() }
        let opened = try openCLIRequest(request)
        do { try socket.send(.init(kind: .accepted, id: id)) }
        catch {
            if let input = opened.input { finishCLIInput(input, truncated: true) }
            throw error
        }
        if request.wait || opened.input != nil {
            attachments.attach(id, tabs: opened.tabs, input: opened.input, wait: request.wait) { kind, message in
                try? socket.send(.init(kind: kind, id: id, message: message))
                socket.interrupt()
            }
        } else {
            try socket.send(.init(kind: .finished, id: id))
        }
        return opened
    }

    func detachCLIInvocation(_ id: UUID) {
        attachments.detach(id)
        sockets[id] = nil
    }

    package func updateCLIInput(_ id: DocumentID, text: String) {
        if isActive { window?.documents.updateStreamingContent(id: id, content: text) }
    }

    package func finishCLIInput(_ id: DocumentID, truncated: Bool) {
        window?.documents.finishStreaming(id: id, truncated: truncated)
    }

    func endCLIHandoffInput(_ id: DocumentID, invocation: UUID, truncated: Bool) {
        finishCLIInput(id, truncated: truncated)
        attachments.inputEnded(invocation)
    }
}
