import Foundation
import LiteEditCore

@MainActor
package final class PluginRegistry {
    package enum ActivationError: Error, Equatable {
        case unknownPlugin(String)
        case disabled(String)
        case mismatchedID(expected: String, actual: String)
        case conflictingCommand(CommandID)
        case conflictingPanel(PanelID)
        case unavailableScope(PluginScope)
        case closed
    }

    private struct Key: Hashable {
        let id: String
        let scope: PluginScope
    }

    @MainActor
    private final class Entry {
        let host: ScopedPluginHost
        var plugin: (any EditorPlugin)?
        var activation: Task<Void, Error>?
        var teardown: Task<Void, Never>?
        var active = false
        var invalidated = false

        init(host: ScopedPluginHost) { self.host = host }
    }

    package private(set) var descriptors: [PluginDescriptor] = []
    private let context: ModuleContext
    private let settings: ModuleSettingsStore?
    private let sinks: PluginHostSinks
    private var entries: [Key: Entry] = [:]
    private var enabledOverrides: [String: Bool] = [:]
    private var contextSubscription: EventBus.Token?
    private var settingsSubscription: EventBus.Token?
    private var closed = false

    package init(context: ModuleContext, settings: ModuleSettingsStore? = nil, sinks: PluginHostSinks = .init()) {
        self.context = context
        self.settings = settings
        self.sinks = sinks
        contextSubscription = context.events.subscribe { [weak self] event in
            self?.documentOrScopeChanged(event)
        }
        settingsSubscription = settings?.events.subscribe { [weak self] event in
            if case let .moduleSettingsChanged(.enabled(id, false)) = event {
                self?.invalidateEntries(id: id.rawValue)
            }
        }
    }

    @discardableResult
    package func register(_ descriptor: PluginDescriptor) -> Bool {
        guard !closed, !descriptor.id.isEmpty, self.descriptor(for: descriptor.id) == nil else { return false }
        descriptors.append(descriptor)
        return true
    }

    package func descriptor(for id: String) -> PluginDescriptor? { descriptors.first { $0.id == id } }

    package func descriptors(matching trigger: PluginTrigger) -> [PluginDescriptor] {
        descriptors.filter { $0.matches(trigger) }
    }

    package func isEnabled(id: String) -> Bool {
        guard let descriptor = descriptor(for: id) else { return false }
        return isEnabled(descriptor)
    }

    package func setEnabled(_ enabled: Bool, id: String) {
        if let module = ModuleID(rawValue: id), let settings {
            settings.setEnabled(enabled, for: module, defaultValue: descriptor(for: id)?.enabledByDefault ?? true)
        } else {
            enabledOverrides[id] = enabled
        }
        if !enabled { invalidateEntries(id: id) }
    }

    @discardableResult
    package func activate(id: String, scope: PluginScope = .window) async throws -> any EditorPlugin {
        let key = Key(id: id, scope: scope.standardized)
        while true {
            try Task.checkCancellation()
            let descriptor = try checkActivation(key)
            if let entry = entries[key] {
                if entry.invalidated {
                    // A failed activation handles its own rollback. A disable has a separate teardown task.
                    if let teardown = entry.teardown { await teardown.value }
                    else if let activation = entry.activation { _ = await activation.result }
                    continue
                }
                if entry.active, let plugin = entry.plugin { return plugin }
                if let activation = entry.activation {
                    try await activation.value
                    try Task.checkCancellation()
                    guard !entry.invalidated, entry.host.isValid, let plugin = entry.plugin else {
                        throw CancellationError()
                    }
                    return plugin
                }
            }
            let host = ScopedPluginHost(instance: PluginInstance(id: id, scope: key.scope), context: context, sinks: sinks)
            let entry = Entry(host: host)
            entries[key] = entry
            entry.activation = Task { try await self.activate(entry, key: key, factory: descriptor.factory) }
            // The new entry follows the same result path as other callers of this generation.
        }
    }

    package func activePlugin(id: String, scope: PluginScope = .window) -> (any EditorPlugin)? {
        guard let entry = entries[Key(id: id, scope: scope.standardized)], entry.active, entry.host.isValid else { return nil }
        return entry.plugin
    }

    package func isActive(id: String, scope: PluginScope = .window) -> Bool {
        activePlugin(id: id, scope: scope) != nil
    }

    @discardableResult
    package func deactivate(id: String, scope: PluginScope = .window) -> Task<Void, Never>? {
        deactivate(Key(id: id, scope: scope.standardized))
    }

    @discardableResult
    package func deactivateAll() -> [Task<Void, Never>] {
        Array(entries.keys).compactMap { deactivate($0) }
    }

    @discardableResult
    package func shutdown() -> [Task<Void, Never>] {
        closed = true
        if let contextSubscription { context.events.unsubscribe(contextSubscription) }
        if let settingsSubscription { settings?.events.unsubscribe(settingsSubscription) }
        return deactivateAll()
    }

    private func activate(_ entry: Entry, key: Key, factory: @MainActor () -> any EditorPlugin) async throws {
        do {
            try Task.checkCancellation()
            let plugin = factory()
            entry.plugin = plugin
            guard plugin.id == key.id else { throw ActivationError.mismatchedID(expected: key.id, actual: plugin.id) }
            try Task.checkCancellation()
            try await plugin.activate(in: entry.host)
            try Task.checkCancellation()
            try entry.host.commit()
            try Task.checkCancellation()
            guard entry.host.isValid, !entry.invalidated else { throw CancellationError() }
            entry.active = true
            context.events.emit(.moduleActivated(key.id))
            try Task.checkCancellation()
            entry.activation = nil
        } catch {
            if !entry.invalidated {
                entry.invalidated = true
                entry.host.invalidate()
                await entry.plugin?.deactivate()
                if entries[key] === entry { entries[key] = nil }
            }
            throw error
        }
    }

    @discardableResult
    private func deactivate(_ key: Key) -> Task<Void, Never>? {
        guard let entry = entries[key] else { return nil }
        if entry.invalidated {
            if let teardown = entry.teardown { return teardown }
            guard let activation = entry.activation else { return nil }
            return Task { _ = await activation.result }
        }
        let wasActive = entry.active
        entry.active = false
        entry.invalidated = true
        let activation = entry.activation
        activation?.cancel()
        let teardown = Task {
            if let activation { _ = await activation.result }
            await entry.plugin?.deactivate()
            if entries[key] === entry { entries[key] = nil }
        }
        entry.teardown = teardown
        entry.host.invalidate()
        if wasActive { context.events.emit(.moduleDeactivated(key.id)) }
        return teardown
    }

    private func invalidateEntries(id: String) {
        for key in Array(entries.keys) where key.id == id { deactivate(key) }
    }

    private func isEnabled(_ descriptor: PluginDescriptor) -> Bool {
        if let module = ModuleID(rawValue: descriptor.id), let settings {
            return settings.isEnabled(module, defaultValue: descriptor.enabledByDefault)
        }
        return enabledOverrides[descriptor.id] ?? descriptor.enabledByDefault
    }

    private func checkActivation(_ key: Key) throws -> PluginDescriptor {
        guard !closed else { throw ActivationError.closed }
        guard let descriptor = descriptor(for: key.id) else { throw ActivationError.unknownPlugin(key.id) }
        guard isEnabled(descriptor) else { throw ActivationError.disabled(key.id) }
        guard key.scope.isAvailable(in: context) else { throw ActivationError.unavailableScope(key.scope) }
        return descriptor
    }

    private func documentOrScopeChanged(_ event: EditorEvent) {
        switch event {
        case .workspaceOpened, .documentClosed, .documentContentChanged, .paneLayoutChanged:
            for (key, entry) in Array(entries) where !entry.invalidated {
                if entry.host.isValid { entry.host.discardStalePublications() }
                else { deactivate(key) }
            }
        default:
            break
        }
    }
}
