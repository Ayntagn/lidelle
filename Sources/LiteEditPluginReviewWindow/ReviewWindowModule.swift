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

    package static var openCommand: CommandDescriptor {
        CommandDescriptor(id: .openReviewWindow, title: "Open in Floating Review Window", shortcut: "r",
                          category: "View", keywords: ["review", "peek"], shortcutDisplay: "⌃⌘R")
    }

    package static func descriptor(for workspace: any WorkspacePluginHost) -> PluginDescriptor {
        PluginDescriptor(id: ModuleID.reviewWindow.rawValue, title: "Review Window", menuCommands: [openCommand],
                         triggers: [.pane(.reviewWindow)]) { [weak workspace] in
            ReviewWindowModule(workspace: workspace)
        }
    }

    private init(workspace: (any WorkspacePluginHost)?) { self.workspace = workspace }

    package func activate(in host: any PluginHost) async throws {
        activation = host
        var command = Self.openCommand
        command.isEnabled = { [weak workspace] in
            guard let workspace else { return false }
            return workspace.canShowReviewWindow && workspace.activeEditor.presentedDocumentID != nil
                && !workspace.showsMediaPreview && !workspace.showingDiff
        }
        host.registerCommand(command) { [weak workspace] in workspace?.reviewActiveDocument() }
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

    package func validate(_ command: CommandID, in panel: NSWindow) -> Bool? {
        guard let review = panels.first(where: { $0.panel === panel }) else { return nil }
        switch command {
        case .closeTab: return panel.attachedSheet == nil
        case .peekDefinition: return panel.attachedSheet == nil && review.visibleEditor != nil
        case .save, .saveAs: return panel.attachedSheet == nil && review.visibleEditor?.isDocumentEditable == true
        case .formatDocument:
            guard panel.attachedSheet == nil, let editor = review.visibleEditor else { return false }
            return workspace?.canFormatReviewDocument(in: editor) == true
        default: return panel.attachedSheet == nil && review.allowsEditorCommand(command)
        }
    }

    @discardableResult
    package func run(_ command: CommandID, in panel: NSWindow) -> Bool {
        guard validate(command, in: panel) == true,
              let review = panels.first(where: { $0.panel === panel }) else { return false }
        switch command {
        case .closeTab: review.dismiss(restoreFocus: true)
        case .peekDefinition:
            if let editor = review.visibleEditor { workspace?.peekReviewDefinition(in: editor, at: editor.navigationOffset) }
        case .save, .saveAs:
            if let editor = review.visibleEditor { workspace?.saveReviewDocument(in: editor, chooseLocation: command == .saveAs) }
        case .formatDocument:
            if let editor = review.visibleEditor { workspace?.formatReviewDocument(in: editor) }
        default: return false
        }
        return true
    }
}
