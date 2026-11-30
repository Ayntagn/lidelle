import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class SearchModule: EditorModule {
    static let panel = SidebarPanel.search
    let id = SearchModule.panel.id.rawValue

    private let openMatch: (URL, WorkspaceSearchLineMatch, NSRange) -> Void
    private let applyBuffers: ([EditorTextEditGroup]) -> Bool
    private var controller: ProjectSearchViewController?
    private var context: ModuleContext?
    private var subscription: EventBus.Token?

    init(openMatch: @escaping (URL, WorkspaceSearchLineMatch, NSRange) -> Void,
         applyBuffers: @escaping ([EditorTextEditGroup]) -> Bool) {
        self.openMatch = openMatch
        self.applyBuffers = applyBuffers
    }

    func activate(context: ModuleContext) async throws {
        self.context = context
        let controller = ProjectSearchViewController(documents: context.documents, applyBuffers: applyBuffers,
                                                     openMatch: openMatch)
        self.controller = controller
        controller.setRoot(context.workspace.rootURL)
        context.panels.register(PanelDescriptor(id: Self.panel.id, placement: .sidebar,
                                               title: Self.panel.title, icon: Self.panel.symbol) {
            controller
        })
        subscription = context.events.subscribe { [weak controller] event in
            switch event {
            case let .workspaceOpened(url): controller?.setRoot(url)
            case .documentSaved, .repositoryCheckout, .repositoryWorktreeChanged: controller?.refreshSearch()
            default: break
            }
        }
    }

    func deactivate() {
        if let subscription { context?.events.unsubscribe(subscription) }
        context?.panels.unregister(Self.panel.id)
        controller?.cancelSearch()
        controller = nil
        context = nil
        subscription = nil
    }
}
