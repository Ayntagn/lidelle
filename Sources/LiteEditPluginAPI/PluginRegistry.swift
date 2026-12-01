import Foundation
import LiteEditCore

package enum PluginRuntimeState: Equatable, Sendable {
    case disabled
    case cold
    case activating
    case active(activationMilliseconds: Double)
    case failed(String)
}

package struct PluginSnapshot: Equatable, Sendable {
    package let id: String
    package let title: String
    package let version: String
    package let summary: String
    package let kind: PluginKind
    package let requires: [String]
    package let supportsIdleUnload: Bool
    package let state: PluginRuntimeState
    package let commandCount: Int
}

@MainActor
package final class PluginRegistry {
    package enum ActivationError: LocalizedError, Equatable {
        case unknownPlugin(String)
        case disabled(String)
        case mismatchedID(expected: String, actual: String)
        case conflictingCommand(CommandID)
        case conflictingPanel(PanelID)
        case unavailableScope(PluginScope)
        case missingDependency(plugin: String, dependency: String)
        case disabledDependency(plugin: String, dependency: String)
        case dependencyCycle([String])
        case closed

        package var errorDescription: String? {
            switch self {
            case let .missingDependency(plugin, dependency):
                return L10n.format("%@ requires the missing plugin %@.", plugin, dependency)
            case let .disabledDependency(plugin, dependency):
                return L10n.format("%@ requires the disabled plugin %@.", plugin, dependency)
            case let .dependencyCycle(ids):
                return L10n.format("Plugin dependency cycle: %@", ids.joined(separator: " → "))
            default:
                return nil
            }
        }
    }

    private struct Key: Hashable {
        let id: String
        let scope: PluginScope
    }

    @MainActor
    private final class Entry {
        let host: ScopedPluginHost
        let requires: [String]
        var plugin: (any EditorPlugin)?
        var activation: Task<Void, Error>?
        var teardown: Task<Void, Never>?
        var activationMilliseconds: Double?
        var invalidated = false

        init(host: ScopedPluginHost, requires: [String]) {
            self.host = host
            self.requires = requires
        }
    }

    package private(set) var descriptors: [PluginDescriptor] = []
    package private(set) var lastErrors: [String: String] = [:]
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
            switch event {
            case let .moduleSettingsChanged(.enabled(module, false)):
                self?.disableEntries(id: module.rawValue)
            case let .moduleSettingsChanged(.pluginEnabled(id, false)):
                self?.disableEntries(id: id)
            default:
                break
            }
        }
    }

    @discardableResult
    package func register(_ descriptor: PluginDescriptor) -> Bool {
        guard !closed, !descriptor.id.isEmpty, self.descriptor(for: descriptor.id) == nil else { return false }
        descriptors.append(descriptor)
        return true
    }

    package func unregister(id: String) {
        guard let index = descriptors.firstIndex(where: { $0.id == id }) else { return }
        descriptors.remove(at: index)
        enabledOverrides[id] = nil
        disableEntries(id: id)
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
        if let settings {
            settings.setPluginEnabled(enabled, for: id, defaultValue: descriptor(for: id)?.enabledByDefault ?? true)
        } else {
            enabledOverrides[id] = enabled
            if !enabled { disableEntries(id: id) }
            context.events.emit(.pluginStateChanged(id))
        }
    }

    package func snapshot(for id: String) -> PluginSnapshot? {
        descriptor(for: id).map(snapshot)
    }

    package func snapshots() -> [PluginSnapshot] { descriptors.map(snapshot) }

    private func snapshot(_ descriptor: PluginDescriptor) -> PluginSnapshot {
        let id = descriptor.id
        let state: PluginRuntimeState
        if !isEnabled(descriptor) {
            state = .disabled
        } else {
            let live = entries.filter { $0.key.id == id && !$0.value.invalidated }
            if let milliseconds = live[Key(id: id, scope: .window)]?.activationMilliseconds
                ?? live.values.compactMap(\.activationMilliseconds).min() {
                state = .active(activationMilliseconds: milliseconds)
            } else if !live.isEmpty {
                state = .activating
            } else {
                state = lastErrors[id].map(PluginRuntimeState.failed) ?? .cold
            }
        }
        return PluginSnapshot(id: id, title: descriptor.title, version: descriptor.version, summary: descriptor.summary,
                              kind: descriptor.kind, requires: descriptor.requires, supportsIdleUnload: descriptor.supportsIdleUnload,
                              state: state, commandCount: descriptor.menuCommands.count)
    }

    @discardableResult
    package func activate(id: String, scope: PluginScope = .window) async throws -> any EditorPlugin {
        let key = Key(id: id, scope: scope.standardized)
        while true {
            try Task.checkCancellation()
            let descriptor = try checkActivation(key)
            if let entry = entries[key] {
                if entry.invalidated {
                    // Retry only after contributions and asynchronous teardown from the old generation are gone.
                    if let teardown = entry.teardown { await teardown.value }
                    else if let activation = entry.activation { _ = await activation.result }
                    continue
                }
                if entry.activationMilliseconds != nil, let plugin = entry.plugin { return plugin }
                if let activation = entry.activation {
                    try await activation.value
                    try Task.checkCancellation()
                    guard !entry.invalidated, entry.host.isValid, let plugin = entry.plugin else {
                        throw CancellationError()
                    }
                    return plugin
                }
            }
            do {
                try validateDependencies(of: descriptor)
            } catch {
                recordFailure(error, for: id)
                throw error
            }
            let host = ScopedPluginHost(instance: PluginInstance(id: id, scope: key.scope), context: context, sinks: sinks)
            let entry = Entry(host: host, requires: descriptor.requires)
            entries[key] = entry
            entry.activation = Task { try await self.activate(entry, key: key, factory: descriptor.factory) }
            context.events.emit(.pluginStateChanged(id))
        }
    }

    package func activePlugin(id: String, scope: PluginScope = .window) -> (any EditorPlugin)? {
        guard let entry = entries[Key(id: id, scope: scope.standardized)],
              entry.activationMilliseconds != nil, entry.host.isValid else { return nil }
        return entry.plugin
    }

    package func isActive(id: String, scope: PluginScope = .window) -> Bool {
        activePlugin(id: id, scope: scope) != nil
    }

    @discardableResult
    package func deactivate(id: String, scope: PluginScope = .window) -> Task<Void, Never>? {
        let key = Key(id: id, scope: scope.standardized)
        guard entries[key] != nil else { return nil }
        return deactivate([key]).last
    }

    package func unloadToCold(id: String) {
        _ = deactivate(entries.keys.filter { $0.id == id && entries[$0]?.activationMilliseconds != nil })
    }

    @discardableResult
    package func deactivateIdlePlugins(keeping protectedIDs: Set<String>) -> [String] {
        guard !entries.isEmpty else { return [] }
        var kept: Set<Key> = []
        func keep(_ key: Key) {
            guard kept.insert(key).inserted, let entry = entries[key] else { return }
            for id in entry.requires { keep(Key(id: id, scope: key.scope)) }
        }
        for (key, entry) in entries where !entry.invalidated {
            if entry.activationMilliseconds == nil || protectedIDs.contains(key.id)
                || descriptor(for: key.id)?.supportsIdleUnload == false {
                keep(key)
            }
        }
        let idle = entries.keys.filter { entries[$0]?.activationMilliseconds != nil && !kept.contains($0) }
        _ = deactivate(idle)
        return Set(idle.map(\.id)).sorted()
    }

    @discardableResult
    package func deactivateAll() -> [Task<Void, Never>] {
        deactivate(Array(entries.keys))
    }

    @discardableResult
    package func shutdown() -> [Task<Void, Never>] {
        closed = true
        if let contextSubscription { context.events.unsubscribe(contextSubscription) }
        if let settingsSubscription { settings?.events.unsubscribe(settingsSubscription) }
        return deactivateAll()
    }

    private func validateDependencies(of root: PluginDescriptor) throws {
        guard !root.requires.isEmpty else { return }
        var path: [String] = []
        var checked: Set<String> = []
        func visit(_ descriptor: PluginDescriptor) throws {
            if checked.contains(descriptor.id) { return }
            if let start = path.firstIndex(of: descriptor.id) {
                throw ActivationError.dependencyCycle(Array(path[start...]) + [descriptor.id])
            }
            path.append(descriptor.id)
            for id in descriptor.requires {
                guard let required = self.descriptor(for: id) else {
                    throw ActivationError.missingDependency(plugin: descriptor.id, dependency: id)
                }
                guard isEnabled(required) else {
                    throw ActivationError.disabledDependency(plugin: descriptor.id, dependency: id)
                }
                try visit(required)
            }
            path.removeLast()
            checked.insert(descriptor.id)
        }
        try visit(root)
    }

    private func activate(_ entry: Entry, key: Key, factory: @MainActor () -> any EditorPlugin) async throws {
        do {
            for dependency in entry.requires {
                try Task.checkCancellation()
                try await activate(id: dependency, scope: key.scope)
            }
            try Task.checkCancellation()
            let started = ContinuousClock.now
            let plugin = factory()
            entry.plugin = plugin
            guard plugin.id == key.id else { throw ActivationError.mismatchedID(expected: key.id, actual: plugin.id) }
            try Task.checkCancellation()
            try await plugin.activate(in: entry.host)
            try Task.checkCancellation()
            try entry.host.commit()
            try Task.checkCancellation()
            guard entry.host.isValid, !entry.invalidated else { throw CancellationError() }
            let elapsed = started.duration(to: .now).components
            entry.activationMilliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            lastErrors[key.id] = nil
            entry.activation = nil
            context.events.emit(.moduleActivated(key.id))
        } catch {
            if !entry.invalidated {
                entry.invalidated = true
                entry.host.invalidate()
                recordFailure(error, for: key.id)
                await entry.plugin?.deactivate()
                if entries[key] === entry { entries[key] = nil }
            }
            throw error
        }
    }

    private func recordFailure(_ error: Error, for id: String) {
        if !(error is CancellationError), isEnabled(id: id) { lastErrors[id] = error.localizedDescription }
        context.events.emit(.pluginStateChanged(id))
    }

    private func deactivate(_ roots: [Key]) -> [Task<Void, Never>] {
        // Invalidate dependents before publishing any events or running cleanup.
        var visited: Set<Key> = []
        var ordered: [Key] = []
        func visit(_ key: Key) {
            guard visited.insert(key).inserted else { return }
            for (other, entry) in entries where other.scope == key.scope && entry.requires.contains(key.id) {
                visit(other)
            }
            ordered.append(key)
        }
        for key in roots { visit(key) }

        var invalidations: [(Key, Entry, Bool)] = []
        let tasks = ordered.compactMap { key -> Task<Void, Never>? in
            guard let entry = entries[key] else { return nil }
            let activation = entry.activation
            if entry.invalidated {
                if let teardown = entry.teardown { return teardown }
                guard let activation else { return nil }
                return Task { _ = await activation.result }
            }
            let wasActive = entry.activationMilliseconds != nil
            entry.activationMilliseconds = nil
            entry.invalidated = true
            activation?.cancel()
            let teardown = Task {
                if let activation { _ = await activation.result }
                await entry.plugin?.deactivate()
                if entries[key] === entry { entries[key] = nil }
            }
            entry.teardown = teardown
            invalidations.append((key, entry, wasActive))
            return teardown
        }
        for (_, entry, _) in invalidations { entry.host.invalidate() }
        for (key, _, wasActive) in invalidations {
            context.events.emit(wasActive ? .moduleDeactivated(key.id) : .pluginStateChanged(key.id))
        }
        return tasks
    }

    private func disableEntries(id: String) {
        lastErrors[id] = nil
        // Visit the dependency key even during the interval before it has its own entry.
        let scopes = Set(entries.compactMap { key, entry in
            key.id == id || entry.requires.contains(id) ? key.scope : nil
        })
        _ = deactivate(scopes.map { Key(id: id, scope: $0) })
    }

    private func isEnabled(_ descriptor: PluginDescriptor) -> Bool {
        settings?.isPluginEnabled(descriptor.id, defaultValue: descriptor.enabledByDefault)
            ?? enabledOverrides[descriptor.id] ?? descriptor.enabledByDefault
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
            let current = entries
            for (key, entry) in current where !entry.invalidated {
                if entry.host.isValid { entry.host.discardStalePublications() }
                else { _ = deactivate([key]) }
            }
        default:
            break
        }
    }
}
