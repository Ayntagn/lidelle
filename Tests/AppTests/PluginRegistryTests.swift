import Foundation
import LiteEditCore
import LiteEditPluginAPI
import XCTest

@MainActor
final class PluginRegistryTests: XCTestCase {
    func testExternalEnablementPersistsAcrossRegistries() throws {
        let suite = "PluginRegistryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let context = makeContext()
        let settings = ModuleSettingsStore(defaults: defaults, events: context.events)
        let id = "com.example.disabled"
        let descriptor = PluginDescriptor(id: id, title: "External") { Probe(id: id) { _ in } }
        let first = PluginRegistry(context: context, settings: settings)
        first.register(descriptor)
        first.setEnabled(false, id: id)
        let reopened = PluginRegistry(context: context, settings: settings)
        reopened.register(descriptor)
        XCTAssertFalse(reopened.isEnabled(id: id))
        XCTAssertEqual(defaults.object(forKey: "LiteEdit.Plugin.External.\(id)") as? Bool, false)
    }

    func testDependenciesActivateInOrderAndDisablingOneInvalidatesItsDependents() async throws {
        let context = makeContext()
        let registry = PluginRegistry(context: context)
        var order: [String] = []
        var events: [EditorEvent] = []
        context.events.subscribe { events.append($0) }
        for (id, requires) in [("a", ["b"]), ("b", ["c"]), ("c", [])] {
            registry.register(PluginDescriptor(id: id, title: id, requires: requires) {
                Probe(id: id) { _ in order.append(id) }
            })
        }

        _ = try await registry.activate(id: "a")
        XCTAssertEqual(order, ["c", "b", "a"])
        XCTAssertEqual(events.compactMap {
            if case let .moduleActivated(id) = $0 { return id }
            return nil
        }, ["c", "b", "a"])

        registry.setEnabled(false, id: "c")
        XCTAssertEqual(registry.snapshots().map(\.state), [.cold, .cold, .disabled])
        XCTAssertEqual(events.compactMap {
            if case let .moduleDeactivated(id) = $0 { return id }
            return nil
        }, ["a", "b", "c"])
        do {
            _ = try await registry.activate(id: "a")
            XCTFail("A disabled transitive dependency must block activation")
        } catch let error as PluginRegistry.ActivationError {
            XCTAssertEqual(error, .disabledDependency(plugin: "b", dependency: "c"))
        }
    }

    func testMissingDependencyAndCycleAreRejectedBeforeAnyFactoryRuns() async throws {
        let registry = PluginRegistry(context: makeContext())
        var factories = 0
        for (id, requires) in [("a", ["b"]), ("b", ["a"]), ("c", ["a", "d"]), ("e", ["d"])] {
            registry.register(PluginDescriptor(id: id, title: id, requires: requires) {
                factories += 1
                return Probe(id: id) { _ in }
            })
        }
        for (id, expected) in [("c", PluginRegistry.ActivationError.dependencyCycle(["a", "b", "a"])),
                                ("e", .missingDependency(plugin: "e", dependency: "d"))] {
            do {
                _ = try await registry.activate(id: id)
                XCTFail("Invalid dependency graph activated")
            } catch let error as PluginRegistry.ActivationError {
                XCTAssertEqual(error, expected)
                guard case let .failed(message)? = registry.snapshot(for: id)?.state else {
                    return XCTFail("Expected a failed lifecycle state for \(id)")
                }
                XCTAssertFalse(message.isEmpty)
            }
        }
        XCTAssertEqual(factories, 0)
        registry.setEnabled(false, id: "e")
        registry.setEnabled(true, id: "e")
        XCTAssertEqual(registry.snapshot(for: "e")?.state, .cold)
    }

    func testIdleUnloadKeepsProtectedPluginsAndTheirRequirements() async throws {
        let registry = PluginRegistry(context: makeContext())
        for (id, requires, supportsIdleUnload) in [
            ("panel", ["shared"], true), ("shared", [], true), ("idle", [], true), ("resident", [], false),
        ] {
            registry.register(PluginDescriptor(id: id, title: id, version: "2.1.0", summary: "Summary",
                                               requires: requires, supportsIdleUnload: supportsIdleUnload) {
                Probe(id: id) { _ in }
            })
        }
        XCTAssertEqual(registry.snapshot(for: "panel")?.state, .cold)
        let idle = try await registry.activate(id: "idle")
        _ = try await registry.activate(id: "panel")
        _ = try await registry.activate(id: "resident")
        let snapshot = try XCTUnwrap(registry.snapshot(for: "panel"))
        XCTAssertEqual(snapshot.version, "2.1.0")
        XCTAssertEqual(snapshot.summary, "Summary")
        XCTAssertEqual(snapshot.requires, ["shared"])
        guard case let .active(milliseconds) = snapshot.state else { return XCTFail("Expected active panel") }
        XCTAssertGreaterThanOrEqual(milliseconds, 0)

        XCTAssertEqual(registry.deactivateIdlePlugins(keeping: ["panel"]), ["idle"])
        XCTAssertTrue(registry.isActive(id: "panel"))
        XCTAssertTrue(registry.isActive(id: "shared"))
        XCTAssertTrue(registry.isActive(id: "resident"))
        XCTAssertTrue(registry.isEnabled(id: "idle"))
        XCTAssertEqual(registry.snapshot(for: "idle")?.state, .cold)
        let restarted = try await registry.activate(id: "idle")
        XCTAssertFalse(restarted === idle)
        registry.unloadToCold(id: "shared")
        XCTAssertEqual(registry.snapshot(for: "shared")?.state, .cold)
        XCTAssertEqual(registry.snapshot(for: "panel")?.state, .cold)
        registry.unregister(id: "idle")
        XCTAssertNil(registry.snapshot(for: "idle"))
        XCTAssertFalse(registry.isActive(id: "idle"))
    }

    func testColdDescriptorsAndRequestsCoalesceWithinEachScope() async throws {
        let context = makeContext()
        let registry = PluginRegistry(context: context)
        let started = Gate()
        let resume = Gate()
        var factories = 0
        let panel = PanelID("feature.sidebar")
        registry.register(PluginDescriptor(id: "feature", title: "Feature", triggers: [.sidebar(panel)]) {
            factories += 1
            let shouldWait = factories == 1
            return Probe { _ in
                if shouldWait {
                    started.open()
                    await resume.wait()
                }
            }
        })

        XCTAssertEqual(registry.descriptors(matching: .sidebar(panel)).map(\.id), ["feature"])
        XCTAssertEqual(factories, 0)
        let first = Task { try await registry.activate(id: "feature") }
        await started.wait()
        let duplicate = Task { try await registry.activate(id: "feature") }
        let document = context.documents.newDocument()
        let documentPlugin = try await registry.activate(id: "feature", scope: .document(document.id))
        resume.open()
        let firstPlugin = try await first.value
        let duplicatePlugin = try await duplicate.value
        XCTAssertTrue(firstPlugin === duplicatePlugin)
        XCTAssertFalse(firstPlugin === documentPlugin)
        XCTAssertEqual(factories, 2)
    }

    func testDescriptorDefaultsAndSettingsChangesControlActivation() async throws {
        let context = makeContext()
        let suite = "PluginRegistryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ModuleSettingsStore(defaults: defaults, events: context.events)
        let registry = PluginRegistry(context: context, settings: settings)
        let id = ModuleID.sourceControl.rawValue
        let command = CommandID("feature.test-settings")
        registry.register(PluginDescriptor(id: id, title: "Feature", enabledByDefault: false) {
            Probe(id: id) { host in
                host.registerCommand(CommandDescriptor(id: command, title: "Run")) {}
            }
        })

        XCTAssertFalse(registry.isEnabled(id: id))
        registry.setEnabled(true, id: id)
        _ = try await registry.activate(id: id)
        XCTAssertNotNil(context.commands.descriptor(for: command))

        settings.setEnabled(false, for: .sourceControl)

        XCTAssertNil(context.commands.descriptor(for: command))
        XCTAssertFalse(registry.isActive(id: id))
    }

    func testActivationCommitsContributionsOnlyAfterSuccess() async throws {
        let context = makeContext()
        let started = Gate()
        let resume = Gate()
        let command = CommandID("feature.run")
        let panel = PanelID("feature.panel")
        var displayed = false
        var received = false
        let registry = PluginRegistry(context: context, sinks: PluginHostSinks { _, contribution in
            if case let .view(.reviewWindow, makeView) = contribution { displayed = makeView?() != nil }
        })
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            Probe { host in
                host.registerCommand(CommandDescriptor(id: command, title: "Run")) {}
                host.registerPanel(PanelDescriptor(id: panel, placement: .sidebar, title: "Panel") { NSObject() })
                host.registerView(in: .reviewWindow) { NSObject() }
                host.subscribe(PluginEventFilter { $0 == .repositoryCommitted }) { _ in received = true }
                started.open()
                await resume.wait()
            }
        })
        let activation = Task { try await registry.activate(id: "feature") }
        await started.wait()
        XCTAssertEqual(registry.snapshot(for: "feature")?.state, .activating)
        context.events.emit(.repositoryCommitted)
        XCTAssertTrue(received)
        XCTAssertFalse(displayed)
        XCTAssertNil(context.commands.descriptor(for: command))
        XCTAssertTrue(context.panels.descriptors.isEmpty)

        resume.open()
        _ = try await activation.value

        XCTAssertTrue(displayed)
        XCTAssertTrue(context.commands.execute(command))
        XCTAssertEqual(context.panels.descriptors.map(\.id), [panel])
    }

    func testFailureRemovesContributionsBeforeTeardownAndAllowsExplicitRetry() async throws {
        let context = makeContext()
        let registry = PluginRegistry(context: context)
        let command = CommandID("feature.command")
        let panel = PanelID("feature.panel")
        var attempts = 0
        var receivedEvents = 0
        var cleanedUp = false
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            attempts += 1
            let shouldFail = attempts == 1
            return Probe(activate: { host in
                host.registerCommand(CommandDescriptor(id: command, title: "Command")) {}
                host.registerPanel(PanelDescriptor(id: panel, placement: .sidebar, title: "Panel") { NSObject() })
                host.subscribe { _ in receivedEvents += 1 }
                host.onTeardown { cleanedUp = true }
                if shouldFail { throw ProbeError.failed }
            }, deactivate: {
                XCTAssertNil(context.commands.descriptor(for: command))
                XCTAssertTrue(context.panels.descriptors.isEmpty)
                XCTAssertTrue(cleanedUp)
            })
        })

        do {
            _ = try await registry.activate(id: "feature")
            XCTFail("The first activation should throw")
        } catch ProbeError.failed {}
        context.events.emit(.repositoryCommitted)
        XCTAssertEqual(receivedEvents, 0)
        XCTAssertFalse(registry.isActive(id: "feature"))
        guard case .failed? = registry.snapshot(for: "feature")?.state else { return XCTFail("Expected failure state") }
        _ = try await registry.activate(id: "feature")
        XCTAssertNotNil(context.commands.descriptor(for: command))
        XCTAssertEqual(context.panels.descriptors.map(\.id), [panel])
        XCTAssertTrue(registry.isActive(id: "feature"))
    }

    func testDisableInvalidatesSuspendedActivationBeforeAsyncDeactivation() async throws {
        let context = makeContext()
        let registry = PluginRegistry(context: context)
        let started = Gate()
        let resume = Gate()
        let tearingDown = Gate()
        let finishTeardown = Gate()
        let early = CommandID("feature.early")
        let late = CommandID("feature.late")
        var attempts = 0
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            attempts += 1
            let first = attempts == 1
            return Probe(activate: { host in
                if first {
                    host.registerCommand(CommandDescriptor(id: early, title: "Early")) {}
                    started.open()
                    await resume.wait()
                    XCTAssertFalse(host.registerCommand(CommandDescriptor(id: late, title: "Late")) {})
                } else {
                    host.registerCommand(CommandDescriptor(id: early, title: "New")) {}
                }
            }, deactivate: {
                if first {
                    tearingDown.open()
                    await finishTeardown.wait()
                }
            })
        })

        let activation = Task { try await registry.activate(id: "feature") }
        await started.wait()
        XCTAssertNil(context.commands.descriptor(for: early))
        registry.setEnabled(false, id: "feature")
        XCTAssertNil(context.commands.descriptor(for: early))
        XCTAssertFalse(registry.isActive(id: "feature"))
        do {
            _ = try await registry.activate(id: "feature")
            XCTFail("Disabled features cannot activate")
        } catch PluginRegistry.ActivationError.disabled("feature") {}
        resume.open()
        await tearingDown.wait()
        registry.setEnabled(true, id: "feature")
        let requesting = Gate()
        let reactivation = Task {
            requesting.open()
            return try await registry.activate(id: "feature")
        }
        await requesting.wait()
        XCTAssertEqual(attempts, 1)
        finishTeardown.open()
        _ = try await reactivation.value
        do {
            _ = try await activation.value
            XCTFail("The initial activation should be invalidated")
        } catch is CancellationError {}
        XCTAssertEqual(context.commands.descriptor(for: early)?.title, "New")
        XCTAssertNil(context.commands.descriptor(for: late))
    }

    func testEditInvalidatesPublishedActionAndStaleWorkCannotRepublish() async throws {
        let context = makeContext()
        let document = context.documents.newDocument()
        let revision = PluginDocumentRevision(documentID: document.id, revision: document.revision)
        var published: [WorkspaceAction] = []
        let registry = PluginRegistry(context: context, sinks: PluginHostSinks { _, contribution in
            if case let .actions(_, actions) = contribution { published = actions }
        })
        var savedHost: (any PluginHost)?
        var applied = 0
        let action = WorkspaceAction(id: "feature.apply", title: "Apply", revisions: [revision]) { applied += 1 }
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            Probe { host in
                savedHost = host
                XCTAssertTrue(host.publishActions([action], for: revision))
            }
        })
        _ = try await registry.activate(id: "feature", scope: .document(document.id))
        let existing = try XCTUnwrap(published.first)
        XCTAssertTrue(existing.perform())
        context.documents.updateContent(id: document.id, content: "New revision")
        XCTAssertTrue(published.isEmpty)
        XCTAssertFalse(existing.perform())
        XCTAssertEqual(savedHost?.publishActions([action], for: revision), false)
        XCTAssertEqual(applied, 1)
    }

    func testWorkspaceActionChecksEveryDocumentBeforeApplyingGroupedEdits() async throws {
        let context = makeContext()
        let first = context.documents.newDocument()
        let second = context.documents.newDocument()
        let revisions = [PluginDocumentRevision(first), PluginDocumentRevision(second)]
        var host: (any PluginHost)?
        let registry = PluginRegistry(context: context)
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            Probe { host = $0 }
        })
        _ = try await registry.activate(id: "feature")
        let publisher = try XCTUnwrap(host)
        var observedContent: String?
        context.events.subscribe { event in
            if case .documentContentChanged(id: first.id, revision: _) = event {
                observedContent = context.documents.document(id: second.id)?.content
            }
        }
        XCTAssertEqual(publisher.withCurrentRevisions(revisions) {
            context.documents.updateContent(id: first.id, content: "First edit")
            context.documents.updateContent(id: second.id, content: "Second edit")
            return true
        }, true)
        XCTAssertEqual(observedContent, "Second edit")
        let latestFirst = try XCTUnwrap(context.documents.document(id: first.id))
        let action = WorkspaceAction(id: "feature.group", title: "Grouped Edit",
                                     revisions: [PluginDocumentRevision(latestFirst), revisions[1]]) {
            context.documents.updateContent(id: first.id, content: "Stale edit")
        }
        XCTAssertFalse(publisher.submit(action))
        XCTAssertEqual(context.documents.document(id: first.id)?.content, "First edit")
    }

    func testClosingDocumentInvalidatesEveryScopedContribution() async throws {
        let context = makeContext()
        let document = context.documents.newDocument()
        let revision = PluginDocumentRevision(document)
        var slots: [PluginSlot: @MainActor () -> AnyObject?] = [:]
        var statuses: [String: PluginStatus] = [:]
        var activities: [String: PluginActivity] = [:]
        var decorations: [PluginDecoration] = []
        let registry = PluginRegistry(context: context, sinks: PluginHostSinks { _, contribution in
            switch contribution {
            case let .view(slot, makeView): slots[slot] = makeView
            case let .status(id, status): statuses[id] = status
            case let .activity(id, activity): activities[id] = activity
            case let .decorations(_, values): decorations = values
            case .actions: break
            }
        })
        registry.register(PluginDescriptor(id: "feature", title: "Feature") {
            Probe { host in
                host.registerView(in: .reviewWindow) { NSObject() }
                host.publishStatus(PluginStatus("Ready"), id: "status", for: revision)
                host.publishActivity(PluginActivity(title: "Indexing"), id: "progress")
                host.publishDecorations([.diagnostic(range: NSRange(location: 0, length: 0), severity: .warning,
                                                    message: "Diagnostic", source: nil)], for: revision)
            }
        })
        _ = try await registry.activate(id: "feature", scope: .document(document.id))
        let makeView = try XCTUnwrap(slots[.reviewWindow])
        XCTAssertNotNil(makeView())
        XCTAssertEqual(statuses["status"]?.text, "Ready")
        XCTAssertEqual(activities["progress"]?.title, "Indexing")
        XCTAssertEqual(decorations.count, 1)

        context.documents.closeDocument(id: document.id)

        XCTAssertNil(makeView())
        XCTAssertTrue(slots.isEmpty)
        XCTAssertTrue(statuses.isEmpty)
        XCTAssertTrue(activities.isEmpty)
        XCTAssertTrue(decorations.isEmpty)
        XCTAssertFalse(registry.isActive(id: "feature", scope: .document(document.id)))
    }

    private func makeContext() -> ModuleContext {
        let events = EventBus()
        return ModuleContext(workspace: WorkspaceService(events: events), documents: DocumentStore(events: events),
                             commands: CommandRegistry(), panels: PanelRegistry(), events: events)
    }

    private enum ProbeError: Error { case failed }

    private final class Probe: EditorPlugin {
        let id: String
        let run: (any PluginHost) async throws -> Void
        let cleanup: () async -> Void

        init(id: String = "feature", activate: @escaping (any PluginHost) async throws -> Void) {
            self.id = id
            self.run = activate
            self.cleanup = {}
        }

        init(activate: @escaping (any PluginHost) async throws -> Void, deactivate: @escaping () async -> Void) {
            self.id = "feature"
            self.run = activate
            self.cleanup = deactivate
        }

        func activate(in host: any PluginHost) async throws { try await run(host) }
        func deactivate() async { await cleanup() }
    }

    @MainActor
    private final class Gate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }
}
