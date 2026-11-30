import Foundation

@MainActor
package protocol EditorModule: AnyObject {
    var id: String { get }
    func activate(context: ModuleContext) async throws
    func deactivate()
}

@MainActor
package struct ModuleContext {
    package let workspace: WorkspaceService
    package let documents: DocumentStore
    package let commands: CommandRegistry
    package let panels: PanelRegistry
    package let events: EventBus

    package init(workspace: WorkspaceService, documents: DocumentStore, commands: CommandRegistry,
                 panels: PanelRegistry, events: EventBus) {
        self.workspace = workspace
        self.documents = documents
        self.commands = commands
        self.panels = panels
        self.events = events
    }
}

@MainActor
package final class ModuleRegistry {
    package enum ActivationError: Error, Equatable {
        case unknownModule(String)
        case mismatchedID(expected: String, actual: String)
    }

    private let context: ModuleContext
    private var factories: [String: () -> any EditorModule] = [:]
    private var activating: [String: Task<Void, Error>] = [:]
    private var active: [String: any EditorModule] = [:]

    package init(context: ModuleContext) {
        self.context = context
    }

    @discardableResult
    package func register(id: String, factory: @escaping () -> any EditorModule) -> Bool {
        guard factories[id] == nil else { return false }
        factories[id] = factory
        return true
    }

    package func activate(id: String) async throws {
        if active[id] != nil { return }
        if let task = activating[id] {
            try await task.value
            return
        }
        guard let factory = factories[id] else { throw ActivationError.unknownModule(id) }

        let task = Task {
            defer { activating[id] = nil }
            try Task.checkCancellation()
            let module = factory()
            guard module.id == id else {
                throw ActivationError.mismatchedID(expected: id, actual: module.id)
            }
            do {
                try await module.activate(context: context)
                try Task.checkCancellation()
            } catch {
                module.deactivate()
                throw error
            }
            active[id] = module
            context.events.emit(.moduleActivated(id))
        }
        activating[id] = task
        try await task.value
    }

    package func deactivate(id: String) {
        activating[id]?.cancel()
        guard let module = active.removeValue(forKey: id) else { return }
        module.deactivate()
        context.events.emit(.moduleDeactivated(id))
    }

    package func isActive(id: String) -> Bool {
        active[id] != nil
    }
}
