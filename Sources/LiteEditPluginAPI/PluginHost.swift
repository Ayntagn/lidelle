import Foundation
import LiteEditCore

package struct PluginDocumentRevision: Hashable, Sendable {
    package let documentID: DocumentID
    package let revision: Int

    package init(documentID: DocumentID, revision: Int) {
        self.documentID = documentID
        self.revision = revision
    }

    package init(_ document: Document) {
        self.init(documentID: document.id, revision: document.revision)
    }
}

package enum PluginDecoration: Equatable, Sendable {
    case diagnostic(range: NSRange, severity: DiagnosticSeverity, message: String, source: String?)
    case lineChange(LineChangeMarker)
}

@MainActor
package struct WorkspaceAction {
    package let id: String
    package let title: String
    package let revisions: [PluginDocumentRevision]
    private let execute: () -> Bool

    package init(id: String, title: String, revisions: [PluginDocumentRevision] = [], perform: @escaping () -> Void) {
        self.init(id: id, title: title, revisions: revisions, execute: {
            perform()
            return true
        })
    }

    package init(id: String, title: String, revisions: [PluginDocumentRevision] = [], execute: @escaping () -> Bool) {
        self.id = id
        self.title = title
        self.revisions = revisions
        self.execute = execute
    }

    @discardableResult
    package func perform() -> Bool { execute() }
}

package struct PluginStatus: Equatable, Sendable {
    package let text: String

    package init(_ text: String) { self.text = text }
}

package struct PluginActivity: Equatable, Sendable {
    package let title: String
    package let detail: String?

    package init(title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }
}

package enum PluginContribution {
    case view(PluginSlot, (@MainActor () -> AnyObject?)?)
    case decorations(PluginDocumentRevision, [PluginDecoration])
    case actions(PluginDocumentRevision, [WorkspaceAction])
    case status(String, PluginStatus?)
    case activity(String, PluginActivity?)
}

package struct PluginHostSinks {
    let update: @MainActor (PluginInstance, PluginContribution) -> Void

    package init(update: @escaping @MainActor (PluginInstance, PluginContribution) -> Void = { _, _ in }) {
        self.update = update
    }
}

@MainActor
package protocol PluginHost: AnyObject {
    var instance: PluginInstance { get }
    var isValid: Bool { get }
    var workspace: WorkspaceService { get }
    var documents: DocumentStore { get }
    var moduleContext: ModuleContext { get }

    @discardableResult
    func registerCommand(_ descriptor: CommandDescriptor, recordInHistory: Bool, action: @escaping () -> Void) -> Bool
    @discardableResult
    func registerPanel(_ descriptor: PanelDescriptor) -> Bool
    @discardableResult
    func registerView(in slot: PluginSlot, makeView: @escaping () -> AnyObject?) -> Bool
    func removeView(in slot: PluginSlot)
    @discardableResult
    func subscribe(_ filter: PluginEventFilter, handler: @escaping (EditorEvent) -> Void) -> EventBus.Token?
    func unsubscribe(_ token: EventBus.Token)
    func emit(_ event: EditorEvent)
    func onTeardown(_ cleanup: @escaping () -> Void)

    func withCurrentRevisions<T>(_ revisions: [PluginDocumentRevision], perform: () throws -> T) rethrows -> T?
    @discardableResult
    func submit(_ action: WorkspaceAction) -> Bool
    @discardableResult
    func publishDecorations(_ decorations: [PluginDecoration], for revision: PluginDocumentRevision) -> Bool
    @discardableResult
    func publishActions(_ actions: [WorkspaceAction], for revision: PluginDocumentRevision) -> Bool
    @discardableResult
    func publishStatus(_ status: PluginStatus?, id: String, for revision: PluginDocumentRevision?) -> Bool
    @discardableResult
    func publishActivity(_ activity: PluginActivity?, id: String, for revision: PluginDocumentRevision?) -> Bool
}

package extension PluginHost {
    @discardableResult
    func registerCommand(_ descriptor: CommandDescriptor, action: @escaping () -> Void) -> Bool {
        registerCommand(descriptor, recordInHistory: true, action: action)
    }

    @discardableResult
    func subscribe(_ handler: @escaping (EditorEvent) -> Void) -> EventBus.Token? {
        subscribe(.all, handler: handler)
    }

    @discardableResult
    func publishStatus(_ status: PluginStatus?, id: String) -> Bool {
        publishStatus(status, id: id, for: nil)
    }

    @discardableResult
    func publishActivity(_ activity: PluginActivity?, id: String) -> Bool {
        publishActivity(activity, id: id, for: nil)
    }
}

@MainActor
final class ScopedPluginHost: PluginHost {
    private enum PublicationKey: Hashable {
        case view(PluginSlot)
        case decorations(DocumentID)
        case actions(DocumentID)
        case status(String)
        case activity(String)
    }

    private struct Publication {
        let token: UUID
        let requirements: [PluginDocumentRevision]
        let primary: PluginDocumentRevision?
        let contribution: PluginContribution
        let removal: PluginContribution
        var delivered = false
    }

    private struct CommandRegistration {
        let descriptor: CommandDescriptor
        let recordInHistory: Bool
        let action: () -> Void
    }

    package let instance: PluginInstance
    package let moduleContext: ModuleContext
    private let sinks: PluginHostSinks
    private var isLive = true
    private var isCommitted = false
    private var stagedCommands: [CommandID: CommandRegistration] = [:]
    private var installedCommands: Set<CommandID> = []
    private var panels: [PanelID: PanelDescriptor] = [:]
    private var installedPanels: Set<PanelID> = []
    private var subscriptions: Set<EventBus.Token> = []
    private var cleanups: [() -> Void] = []
    private var publications: [PublicationKey: Publication] = [:]

    package var workspace: WorkspaceService { moduleContext.workspace }
    package var documents: DocumentStore { moduleContext.documents }
    package var isValid: Bool { isLive && instance.scope.isAvailable(in: moduleContext) }

    init(instance: PluginInstance, context: ModuleContext, sinks: PluginHostSinks) {
        self.instance = instance
        moduleContext = context
        self.sinks = sinks
    }

    package func registerCommand(_ descriptor: CommandDescriptor, recordInHistory: Bool, action: @escaping () -> Void) -> Bool {
        let id = descriptor.id
        guard isValid, stagedCommands[id] == nil, !moduleContext.commands.hasBinding(for: id) else { return false }
        let registration = CommandRegistration(descriptor: descriptor, recordInHistory: recordInHistory, action: action)
        if isCommitted { return install(registration) }
        stagedCommands[id] = registration
        return true
    }

    package func registerPanel(_ descriptor: PanelDescriptor) -> Bool {
        let id = descriptor.id
        guard isValid, panels[id] == nil, !moduleContext.panels.descriptors.contains(where: { $0.id == id }) else {
            return false
        }
        if isCommitted, !install(descriptor) { return false }
        panels[id] = descriptor
        return true
    }

    package func registerView(in slot: PluginSlot, makeView: @escaping () -> AnyObject?) -> Bool {
        let key = PublicationKey.view(slot)
        guard publications[key] == nil else { return false }
        return publish(key, removal: .view(slot, nil)) { token in
            .view(slot, { [weak self] in
                guard self?.isPublished(key, token: token) == true else { return nil }
                return makeView()
            })
        }
    }

    package func removeView(in slot: PluginSlot) { remove(.view(slot)) }

    package func subscribe(_ filter: PluginEventFilter, handler: @escaping (EditorEvent) -> Void) -> EventBus.Token? {
        guard isValid else { return nil }
        let token = moduleContext.events.subscribe { [weak self] event in
            guard self?.isValid == true, filter.includes(event) else { return }
            handler(event)
        }
        subscriptions.insert(token)
        return token
    }

    package func unsubscribe(_ token: EventBus.Token) {
        guard subscriptions.remove(token) != nil else { return }
        moduleContext.events.unsubscribe(token)
    }

    package func emit(_ event: EditorEvent) {
        if isValid { moduleContext.events.emit(event) }
    }

    package func onTeardown(_ cleanup: @escaping () -> Void) {
        if isValid { cleanups.append(cleanup) }
        else { cleanup() }
    }

    package func withCurrentRevisions<T>(_ revisions: [PluginDocumentRevision], perform: () throws -> T) rethrows -> T? {
        guard isValid, revisions.allSatisfy(isCurrent) else { return nil }
        return try documents.withDeferredEvents(perform)
    }

    package func submit(_ action: WorkspaceAction) -> Bool {
        guard isCommitted else { return false }
        return withCurrentRevisions(action.revisions) { action.perform() } ?? false
    }

    package func publishDecorations(_ decorations: [PluginDecoration], for revision: PluginDocumentRevision) -> Bool {
        let key = PublicationKey.decorations(revision.documentID)
        guard !decorations.isEmpty else { return clear(key, primary: revision) }
        return publish(key, primary: revision, removal: .decorations(revision, [])) { _ in
            .decorations(revision, decorations)
        }
    }

    package func publishActions(_ actions: [WorkspaceAction], for revision: PluginDocumentRevision) -> Bool {
        let key = PublicationKey.actions(revision.documentID)
        guard !actions.isEmpty else { return clear(key, primary: revision) }
        let requirements = actions.flatMap(\.revisions)
        return publish(key, primary: revision, requirements: requirements, removal: .actions(revision, [])) { token in
            .actions(revision, actions.map { action in
                WorkspaceAction(id: action.id, title: action.title, revisions: action.revisions, execute: { [weak self] in
                    guard let self, self.isPublished(key, token: token) else { return false }
                    return self.withCurrentRevisions([revision] + action.revisions) { action.perform() } ?? false
                })
            })
        }
    }

    package func publishStatus(_ status: PluginStatus?, id: String, for revision: PluginDocumentRevision?) -> Bool {
        let key = PublicationKey.status(id)
        guard let status else { return clear(key, primary: revision) }
        return publish(key, primary: revision, removal: .status(id, nil)) { _ in .status(id, status) }
    }

    package func publishActivity(_ activity: PluginActivity?, id: String, for revision: PluginDocumentRevision?) -> Bool {
        let key = PublicationKey.activity(id)
        guard let activity else { return clear(key, primary: revision) }
        return publish(key, primary: revision, removal: .activity(id, nil)) { _ in .activity(id, activity) }
    }

    func discardStalePublications() {
        let stale = publications.filter { !accepts($0.value.primary, requirements: $0.value.requirements) }
        for (key, publication) in stale where publications[key]?.token == publication.token { remove(key) }
    }

    func commit() throws {
        guard isValid else { throw CancellationError() }
        for id in stagedCommands.keys where moduleContext.commands.hasBinding(for: id) {
            throw PluginRegistry.ActivationError.conflictingCommand(id)
        }
        for descriptor in moduleContext.panels.descriptors where panels[descriptor.id] != nil {
            throw PluginRegistry.ActivationError.conflictingPanel(descriptor.id)
        }
        for (id, command) in stagedCommands {
            guard install(command) else { throw PluginRegistry.ActivationError.conflictingCommand(id) }
        }
        stagedCommands.removeAll()
        for panel in panels.values {
            guard install(panel) else { throw PluginRegistry.ActivationError.conflictingPanel(panel.id) }
        }
        isCommitted = true
        for (key, publication) in Array(publications) { deliver(key, token: publication.token) }
    }

    func invalidate() {
        guard isLive else { return }
        isLive = false
        for token in subscriptions { moduleContext.events.unsubscribe(token) }
        subscriptions.removeAll()
        stagedCommands.removeAll()
        for id in installedCommands { moduleContext.commands.unregister(id) }
        installedCommands.removeAll()
        for id in installedPanels { moduleContext.panels.unregister(id) }
        installedPanels.removeAll()
        panels.removeAll()
        let removals = publications.values.filter(\.delivered).map(\.removal)
        publications.removeAll()
        for removal in removals { sinks.update(instance, removal) }
        let pending = cleanups
        cleanups.removeAll()
        for cleanup in pending.reversed() { cleanup() }
    }

    private func install(_ registration: CommandRegistration) -> Bool {
        let id = registration.descriptor.id
        guard isValid, moduleContext.commands.register(registration.descriptor,
            recordInHistory: registration.recordInHistory, action: { [weak self] in
                guard let self, self.isValid, self.isCommitted else { return }
                registration.action()
            }) else { return false }
        guard isValid else {
            moduleContext.commands.unregister(id)
            return false
        }
        installedCommands.insert(id)
        return true
    }

    private func install(_ descriptor: PanelDescriptor) -> Bool {
        let id = descriptor.id
        guard isValid, moduleContext.panels.register(PanelDescriptor(id: id, placement: descriptor.placement,
            title: descriptor.title, icon: descriptor.icon, badge: descriptor.badge, makeView: { [weak self] in
                guard let self, self.isValid, self.isCommitted, let panel = self.panels[id] else { return NSObject() }
                return panel.makeView()
            })) else { return false }
        installedPanels.insert(id)
        return true
    }

    private func isCurrent(_ revision: PluginDocumentRevision) -> Bool {
        documents.document(id: revision.documentID)?.revision == revision.revision
    }

    private func accepts(_ primary: PluginDocumentRevision?, requirements: [PluginDocumentRevision] = []) -> Bool {
        guard isValid, requirements.allSatisfy(isCurrent) else { return false }
        guard let primary else { return true }
        return instance.scope.contains(primary.documentID, in: moduleContext) && isCurrent(primary)
    }

    private func isPublished(_ key: PublicationKey, token: UUID) -> Bool {
        guard let publication = publications[key], publication.token == token, publication.delivered else { return false }
        return accepts(publication.primary, requirements: publication.requirements)
    }

    private func publish(_ key: PublicationKey, primary: PluginDocumentRevision? = nil,
                         requirements: [PluginDocumentRevision] = [], removal: PluginContribution,
                         makeContribution: (UUID) -> PluginContribution) -> Bool {
        guard accepts(primary, requirements: requirements) else { return false }
        let token = UUID()
        publications[key] = Publication(token: token, requirements: requirements, primary: primary,
                                        contribution: makeContribution(token), removal: removal)
        if isCommitted { deliver(key, token: token) }
        return true
    }

    private func deliver(_ key: PublicationKey, token: UUID) {
        guard var publication = publications[key], publication.token == token,
              accepts(publication.primary, requirements: publication.requirements) else { return }
        publication.delivered = true
        publications[key] = publication
        sinks.update(instance, publication.contribution)
    }

    private func clear(_ key: PublicationKey, primary: PluginDocumentRevision?) -> Bool {
        guard accepts(primary) else { return false }
        remove(key)
        return true
    }

    private func remove(_ key: PublicationKey) {
        guard let publication = publications.removeValue(forKey: key), publication.delivered else { return }
        sinks.update(instance, publication.removal)
    }
}
