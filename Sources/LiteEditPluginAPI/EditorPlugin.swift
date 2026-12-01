import Foundation
import LiteEditCore
import UniformTypeIdentifiers

@MainActor
package protocol EditorPlugin: AnyObject {
    var id: String { get }
    func activate(in host: any PluginHost) async throws
    func deactivate() async
}

package enum PluginScope: Hashable, Sendable {
    case window
    case workspace(URL)
    case pane(PaneID)
    case document(DocumentID)

    var standardized: Self {
        guard case let .workspace(url) = self else { return self }
        return .workspace(URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true))
    }

    @MainActor
    func isAvailable(in context: ModuleContext) -> Bool {
        switch self {
        case .window: return true
        case let .workspace(url): return context.workspace.rootURL?.path == url.path
        case let .pane(id): return context.documents.paneTree.pane(id: id) != nil
        case let .document(id): return context.documents.document(id: id) != nil
        }
    }

    @MainActor
    func contains(_ documentID: DocumentID, in context: ModuleContext) -> Bool {
        switch self {
        case let .document(id): return id == documentID
        case let .pane(id): return context.documents.paneTree.activeDocumentID(in: id) == documentID
        case .window, .workspace: return true
        }
    }
}

package struct PluginInstance: Hashable, Sendable {
    package let id: String
    package let scope: PluginScope
    package let generation = UUID()
}

package enum PluginSlot: Hashable, Sendable {
    case sidebar(PanelID)
    case inspector(PanelID)
    case editorPane
    case paneAccessory
    case bottomDrawer(PanelID)
    case overlay(PanelID)
    case reviewWindow
}

package enum PluginTrigger: Hashable, Sendable {
    case sidebar(PanelID)
    case pane(PluginSlot)
    case uniformType(String)
    case command(CommandID)

    fileprivate func accepts(_ trigger: Self) -> Bool {
        if self == trigger { return true }
        guard case let .uniformType(expected) = self, case let .uniformType(actual) = trigger,
              let parent = UTType(expected), let child = UTType(actual) else { return false }
        return child.conforms(to: parent)
    }
}

package enum PluginKind: Equatable, Hashable, Sendable {
    case builtin
    case external(URL)
}

package struct PluginDescriptor {
    package let id: String
    package let title: String
    package let version: String
    package let summary: String
    package let kind: PluginKind
    package let requires: [String]
    package let supportsIdleUnload: Bool
    package let keywords: [String]
    package let menuCommands: [CommandDescriptor]
    package let triggers: [PluginTrigger]
    package let enabledByDefault: Bool
    package let commandAvailability: (@MainActor (CommandID) -> Bool)?
    package let commandDispatch: (@MainActor (CommandID) -> Void)?
    package let commandsAvailableWhenDisabled: Set<CommandID>
    let factory: @MainActor () -> any EditorPlugin

    package init(id: String, title: String, version: String = "1.0.0", summary: String = "",
                 kind: PluginKind = .builtin, requires: [String] = [], supportsIdleUnload: Bool = true,
                 keywords: [String] = [], menuCommands: [CommandDescriptor] = [],
                 triggers: [PluginTrigger] = [], enabledByDefault: Bool = true,
                 commandAvailability: (@MainActor (CommandID) -> Bool)? = nil,
                 commandDispatch: (@MainActor (CommandID) -> Void)? = nil,
                 commandsAvailableWhenDisabled: Set<CommandID> = [],
                 factory: @escaping @MainActor () -> any EditorPlugin) {
        self.id = id
        self.version = version
        self.kind = kind
        self.requires = requires
        self.supportsIdleUnload = supportsIdleUnload
        self.title = kind == .builtin ? L10n.text(title) : title
        self.summary = kind == .builtin && !summary.isEmpty ? L10n.text(summary) : summary
        self.keywords = keywords.flatMap { keyword in
            let localized = L10n.text(keyword)
            return localized == keyword ? [keyword] : [keyword, localized]
        }
        self.menuCommands = menuCommands
        self.triggers = triggers
        self.enabledByDefault = enabledByDefault
        self.commandAvailability = commandAvailability
        self.commandDispatch = commandDispatch
        self.commandsAvailableWhenDisabled = commandsAvailableWhenDisabled
        self.factory = factory
    }

    package func matches(_ trigger: PluginTrigger) -> Bool {
        if case let .command(id) = trigger, menuCommands.contains(where: { $0.id == id }) { return true }
        return triggers.contains { $0.accepts(trigger) }
    }
}

package struct PluginEventFilter {
    private let matches: (EditorEvent) -> Bool

    package init(_ matches: @escaping (EditorEvent) -> Bool) { self.matches = matches }

    package static var all: Self { Self { _ in true } }

    package static func document(_ id: DocumentID) -> Self {
        Self { event in
            switch event {
            case let .documentOpened(document), let .documentClosed(document),
                 let .documentEditabilityChanged(document), let .documentLanguageChanged(document),
                 let .documentFileURLChanged(document), let .documentDiskStateChanged(document),
                 let .documentContentChanged(document, _), let .documentSaved(document, _, _):
                return document == id
            case let .activeDocumentChanged(document), let .paneFocusChanged(_, document):
                return document == id
            default:
                return false
            }
        }
    }

    func includes(_ event: EditorEvent) -> Bool { matches(event) }
}
