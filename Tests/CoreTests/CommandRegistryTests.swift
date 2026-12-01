import LiteEditCore
import XCTest

final class CommandRegistryTests: XCTestCase {
    @MainActor
    private final class Availability {
        var isEnabled = false
    }

    @MainActor
    func testSearchBuildsAliasesLazilyAndRebuildsAfterEviction() {
        var indexing: [String] = []
        let commands = CommandRegistry(searchAliases: { descriptor in
            indexing.append(descriptor.title)
            return ["Alias \(descriptor.title)"]
        })
        let id = CommandID("action")
        commands.registerFallback(.init(id: id, title: "Cold")) {}
        XCTAssertEqual(commands.descriptor(for: id)?.title, "Cold")
        XCTAssertTrue(indexing.isEmpty)
        XCTAssertEqual(commands.searchCommands(query: "alias cold").map(\.id), [id])
        XCTAssertEqual(commands.searchCommands(query: "cold").map(\.id), [id])
        XCTAssertEqual(indexing, ["Cold"])

        commands.register(.init(id: id, title: "Ready")) {}
        XCTAssertTrue(commands.searchCommands(query: "cold").isEmpty)
        XCTAssertEqual(commands.searchCommands(query: "alias ready").map(\.id), [id])
        commands.clearSearchCache()
        XCTAssertEqual(commands.searchCommands(query: "ready").map(\.id), [id])
        XCTAssertEqual(indexing, ["Cold", "Ready", "Ready"])
        commands.unregister(id)
        XCTAssertEqual(commands.searchCommands(query: "cold").map(\.id), [id])
    }

    @MainActor
    func testSearchMatchesAbbreviationsAliasesAndCategories() async {
        let commands = CommandRegistry()
        let split = CommandID("split")
        let symbols = CommandID("symbols")
        commands.register(.init(id: split, title: "Split Right", category: "View",
                                keywords: ["side by side"], shortcutDisplay: "⌘\\")) {}
        commands.register(.init(id: symbols, title: "Workspace Symbols", category: "Language")) {}

        XCTAssertEqual(commands.searchCommands(query: "spr").map(\.id), [split])
        XCTAssertEqual(commands.searchCommands(query: "side by side").map(\.id), [split])
        XCTAssertEqual(commands.searchCommands(query: "language sym").map(\.id), [symbols])
        XCTAssertEqual(commands.searchCommands(query: "☃").map(\.id), [])
        XCTAssertEqual(commands.descriptor(for: split)?.shortcutDisplay, "⌘\\")
    }

    @MainActor
    func testSearchAndExecutionHonorLiveAvailability() async {
        let commands = CommandRegistry()
        let id = CommandID("split")
        let availability = Availability()
        var count = 0
        commands.register(.init(id: id, title: "Split Right", isEnabled: { availability.isEnabled })) { count += 1 }

        XCTAssertTrue(commands.searchCommands(query: "split").isEmpty)
        XCTAssertFalse(commands.execute(id))
        availability.isEnabled = true
        XCTAssertEqual(commands.searchCommands(query: "split").map(\.id), [id])
        XCTAssertTrue(commands.execute(id))
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testRecentExecutionsBreakTiesAndRetainOnlyFiveDistinctCommands() async {
        let commands = CommandRegistry()
        let ids = (0..<7).map { CommandID("action-\($0)") }
        for (index, id) in ids.enumerated() {
            commands.register(.init(id: id, title: "Action \(index)")) {}
        }
        for id in ids.dropFirst() { XCTAssertTrue(commands.execute(id)) }

        XCTAssertEqual(commands.searchCommands(query: "action").map(\.id),
                       [ids[6], ids[5], ids[4], ids[3], ids[2], ids[0], ids[1]])
        commands.recordExecution(ids[3])
        commands.recordExecution(CommandID("missing"))
        XCTAssertEqual(commands.searchCommands(query: "").map(\.id),
                       [ids[3], ids[6], ids[5], ids[4], ids[2], ids[0], ids[1]])
    }
}
