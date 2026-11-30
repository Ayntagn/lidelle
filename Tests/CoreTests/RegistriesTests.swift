import Foundation
import XCTest
import LiteEditCore

final class RegistriesTests: XCTestCase {
    @MainActor
    func testCommandRegistrationExecutionAndRemoval() async {
        let commands = CommandRegistry()
        let id = CommandID("editor.find")
        let descriptor = CommandDescriptor(id: id, title: "Find", shortcut: "f")
        var executions = 0

        XCTAssertFalse(commands.execute(id))
        XCTAssertTrue(commands.register(descriptor) { executions += 1 })
        XCTAssertFalse(commands.register(descriptor) { executions += 100 })
        XCTAssertEqual(commands.descriptor(for: id)?.shortcut, "f")
        XCTAssertTrue(commands.execute(id))
        commands.unregister(id)
        XCTAssertFalse(commands.execute(id))
        XCTAssertEqual(executions, 1)
    }

    @MainActor
    func testEventBusDeliversNestedEventsInOrderAndUnsubscribesByToken() async {
        let events = EventBus()
        var observed: [EditorEvent] = []
        let first = events.subscribe { event in
            if event == .moduleActivated("sample") { events.emit(.moduleDeactivated("sample")) }
        }
        let second = events.subscribe { observed.append($0) }
        events.emit(.moduleActivated("sample"))
        events.unsubscribe(first)
        events.emit(.moduleActivated("sample"))
        events.unsubscribe(second)
        events.emit(.moduleDeactivated("sample"))
        XCTAssertEqual(observed, [.moduleActivated("sample"), .moduleDeactivated("sample"), .moduleActivated("sample")])
    }

    @MainActor
    func testLazyModuleActivationSharesConcurrentCallsAndRemovesPanelOnDeactivation() async throws {
        let context = makeContext()
        let registry = ModuleRegistry(context: context)
        var instances = 0
        var observed: [EditorEvent] = []
        context.events.subscribe { observed.append($0) }
        registry.register(id: "sample") {
            instances += 1
            return SampleModule()
        }

        XCTAssertEqual(instances, 0)
        XCTAssertFalse(registry.isActive(id: "sample"))
        async let first: Void = registry.activate(id: "sample")
        async let second: Void = registry.activate(id: "sample")
        _ = try await (first, second)
        XCTAssertEqual(instances, 1)
        XCTAssertTrue(registry.isActive(id: "sample"))
        let panel = try XCTUnwrap(context.panels.descriptors.first)
        XCTAssertEqual(panel.title, "Sample")
        XCTAssertTrue(panel.makeView() is NSObject)

        registry.deactivate(id: "sample")
        registry.deactivate(id: "sample")
        XCTAssertTrue(context.panels.descriptors.isEmpty)
        XCTAssertFalse(registry.isActive(id: "sample"))
        XCTAssertEqual(observed, [.moduleActivated("sample"), .moduleDeactivated("sample")])
        try await registry.activate(id: "sample")
        XCTAssertEqual(instances, 2)
        registry.deactivate(id: "sample")
    }

    @MainActor
    func testFailedActivationCleansUpAndCanRetry() async throws {
        let context = makeContext()
        let registry = ModuleRegistry(context: context)
        var shouldFail = true
        registry.register(id: "sample") { SampleModule(shouldFail: shouldFail) }
        do {
            try await registry.activate(id: "sample")
            XCTFail("Expected the module to fail activation")
        } catch SampleModule.Failure.requested {}
        XCTAssertFalse(registry.isActive(id: "sample"))
        XCTAssertTrue(context.panels.descriptors.isEmpty)

        shouldFail = false
        try await registry.activate(id: "sample")
        XCTAssertTrue(registry.isActive(id: "sample"))
        registry.deactivate(id: "sample")
    }

    @MainActor
    func testActivatingOneSidebarModuleLeavesOtherModuleUnconstructed() async throws {
        let context = makeContext()
        let registry = ModuleRegistry(context: context)
        var constructed: [String] = []
        for name in ["search", "sourceControl"] {
            registry.register(id: name) {
                constructed.append(name)
                return SampleModule(id: name)
            }
        }

        XCTAssertTrue(constructed.isEmpty)
        XCTAssertTrue(context.panels.descriptors.isEmpty)
        try await registry.activate(id: "search")
        XCTAssertEqual(constructed, ["search"])
        XCTAssertFalse(registry.isActive(id: "sourceControl"))
        XCTAssertEqual(context.panels.descriptors.map(\.id), [PanelID("search.panel")])

        try await registry.activate(id: "sourceControl")
        registry.deactivate(id: "search")
        XCTAssertFalse(registry.isActive(id: "search"))
        XCTAssertTrue(registry.isActive(id: "sourceControl"))
        XCTAssertEqual(context.panels.descriptors.map(\.id), [PanelID("sourceControl.panel")])
        registry.deactivate(id: "sourceControl")
        XCTAssertTrue(context.panels.descriptors.isEmpty)
    }

    @MainActor
    private func makeContext() -> ModuleContext {
        let events = EventBus()
        return ModuleContext(workspace: WorkspaceService(events: events), documents: DocumentStore(events: events),
                             commands: CommandRegistry(), panels: PanelRegistry(), events: events)
    }
}

@MainActor
private final class SampleModule: EditorModule {
    enum Failure: Error { case requested }

    let id: String
    private let shouldFail: Bool
    private var panelID: PanelID { PanelID(id + ".panel") }
    private var panels: PanelRegistry?

    init(id: String = "sample", shouldFail: Bool = false) {
        self.id = id
        self.shouldFail = shouldFail
    }

    func activate(context: ModuleContext) async throws {
        panels = context.panels
        context.panels.register(PanelDescriptor(id: panelID, placement: .sidebar, title: "Sample") { NSObject() })
        await Task.yield()
        if shouldFail { throw Failure.requested }
    }

    func deactivate() {
        panels?.unregister(panelID)
    }
}
