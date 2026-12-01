import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
package final class ReviewWindowModule: ReviewWindowPlugin {
    package let id = ModuleID.reviewWindow.rawValue
    private weak var workspace: (any WorkspacePluginHost)?
    private weak var activation: (any PluginHost)?
    package private(set) var panels: [ReviewPanelController] = []
    package var hasOpenPanels: Bool { !panels.isEmpty }

    package static var openCommand: CommandDescriptor {
        CommandDescriptor(id: .openReviewWindow, title: "Open Review Window", shortcut: "r", category: "View",
                                 keywords: ["floating review", "peek"], aliases: ["Open in Floating Review Window"],
                                 shortcutDisplay: "⌃⌘R")
    }

    package static let panelMenuCommands: [(descriptor: CommandDescriptor, modifiers: NSEvent.ModifierFlags)] = [
        (CommandDescriptor(id: .promoteReviewWindow, title: "Promote Review Window", shortcut: "\r", category: "Review Window",
                           keywords: ["open", "main", "pane"], shortcutDisplay: "⌘↩"), .command),
        (CommandDescriptor(id: .pinReviewWindow, title: "Pin Review Window", shortcut: "t", category: "Review Window",
                           keywords: ["floating", "always on top"], shortcutDisplay: "⇧⌘T"), [.command, .shift]),
        (CommandDescriptor(id: .toggleReviewEditLock, title: "Toggle Review Edit Lock", shortcut: "e", category: "Review Window",
                           keywords: ["read-only", "quick edit"], shortcutDisplay: "⌘E"), .command),
    ]

    static let applyCommand = CommandDescriptor(id: .applyReviewDiff, title: "Apply Diff", shortcut: "\r", category: "Review Window",
                                                keywords: ["quick fix"], shortcutDisplay: "⌘↩")
    static let resultCommands = [
        CommandDescriptor(id: .previousReviewResult, title: "Previous Review Result", shortcut: String(UnicodeScalar(NSUpArrowFunctionKey)!),
                          category: "Review Window", shortcutDisplay: "⌃⌘↑"),
        CommandDescriptor(id: .nextReviewResult, title: "Next Review Result", shortcut: String(UnicodeScalar(NSDownArrowFunctionKey)!),
                          category: "Review Window", shortcutDisplay: "⌃⌘↓"),
    ]

    private static var panelCommands: [CommandDescriptor] { panelMenuCommands.map(\.descriptor) + [applyCommand] + resultCommands }

    package static func descriptor(for workspace: any WorkspacePluginHost) -> PluginDescriptor {
        // Panel actions become available only after a review window has been opened.
        let commands = [openCommand] + panelCommands.map { command in
            var command = command
            command.isEnabled = { false }
            return command
        }
        return PluginDescriptor(id: ModuleID.reviewWindow.rawValue, title: "Review Window",
                                summary: "Inspect source, diffs, and command output in a floating window.",
                                menuCommands: commands, triggers: [.pane(.reviewWindow)],
                                commandAvailability: { [weak workspace] id in
            id == .openReviewWindow && workspace.map(Self.canOpenActiveDocument) == true
        }) { [weak workspace] in
            ReviewWindowModule(workspace: workspace)
        }
    }

    private init(workspace: (any WorkspacePluginHost)?) { self.workspace = workspace }

    private static func canOpenActiveDocument(in workspace: any WorkspacePluginHost) -> Bool {
        workspace.canShowReviewWindow && workspace.activeEditor.presentedDocumentID != nil
            && !workspace.showsMediaPreview && !workspace.showingDiff
    }

    package func activate(in host: any PluginHost) async throws {
        activation = host
        var command = Self.openCommand
        command.isEnabled = { [weak workspace] in
            workspace.map(Self.canOpenActiveDocument) == true
        }
        host.registerCommand(command) { [weak workspace] in workspace?.reviewActiveDocument() }
        for var command in Self.panelCommands {
            let id = command.id
            command.isEnabled = { [weak self] in self?.focusedReview?.validate(id) == true }
            host.registerCommand(command) { [weak self] in self?.focusedReview?.run(id) }
        }
        host.onTeardown { [weak self] in self?.closeAll() }
        host.subscribe { [weak self] event in
            guard let self else { return }
            switch event {
            case .workspaceOpened:
                self.closeAll()
            case let .documentClosed(id):
                for panel in self.panels where panel.currentLiveDocumentID == id {
                    panel.dismiss(restoreFocus: true)
                }
            default: break
            }
        }
    }

    package func deactivate() async {
        closeAll()
        activation = nil
    }

    package func show(_ request: ReviewRequest, from source: NSView?) {
        guard activation?.isValid == true, let workspace, !workspace.isClosing, let window = workspace.window else { return }
        if case let .source(results, selected, _) = request, !results.indices.contains(selected) { return }
        let panel: ReviewPanelController
        if let reusable = panels.first(where: { !$0.isPinned }) {
            panel = reusable
        } else {
            panel = ReviewPanelController(workspace: workspace)
            panel.onClose = { [weak self] panel in self?.panels.removeAll { $0 === panel } }
            panel.onPinChange = { [weak self] current in
                guard !current.isPinned else { return }
                self?.panels.first(where: { !$0.isPinned && $0 !== current })?.dismiss(restoreFocus: false)
            }
            panels.append(panel)
        }
        panel.present(request, from: source, in: window)
    }

    package func closeAll() {
        for panel in panels { panel.dismiss(restoreFocus: false) }
    }

    package func hasMarkedText(for document: DocumentID) -> Bool {
        panels.contains { $0.currentLiveDocumentID == document && ($0.panel.firstResponder as? NSTextView)?.hasMarkedText() == true }
    }

    package func finishMarkedText() {
        for panel in panels { panel.visibleEditor?.finishMarkedText() }
    }

    package func editor(in panel: NSWindow) -> EditorViewController? {
        panels.first { $0.panel === panel }?.visibleEditor
    }

    private var focusedReview: ReviewPanelController? {
        guard let key = NSApp.keyWindow else { return nil }
        return panels.first { $0.panel === key || $0.panel === key.parent }
    }

    package func handleKey(_ event: NSEvent, in panel: NSWindow) -> Bool {
        panels.first { $0.panel === panel }?.handleKey(event) == true
    }

    package func validate(_ command: CommandID, in panel: NSWindow) -> Bool? {
        panels.first { $0.panel === panel }?.validate(command)
    }

    @discardableResult
    package func run(_ command: CommandID, in panel: NSWindow) -> Bool {
        panels.first { $0.panel === panel }?.run(command) == true
    }
}
