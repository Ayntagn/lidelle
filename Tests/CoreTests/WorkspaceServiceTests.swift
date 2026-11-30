import Foundation
import XCTest
import LiteEditCore

final class WorkspaceServiceTests: TemporaryDirectoryTestCase {
    @MainActor
    func testTreeAndFileIndexUseSameExclusionsAndFuzzyRanking() async throws {
        let events = EventBus()
        let workspace = WorkspaceService(events: events)
        var observed: [EditorEvent] = []
        events.subscribe { observed.append($0) }

        for path in ["Sources", ".git", ".build", "node_modules"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(path), withIntermediateDirectories: false)
        }
        for path in ["Sources/parser.go", "Sources/partial.go", "compare.go", ".hidden", ".git/config", ".build/parser", "node_modules/package.json"] {
            try Data().write(to: directory.appendingPathComponent(path))
        }

        workspace.openFolder(directory)
        workspace.refreshFileIndex()
        XCTAssertEqual(observed, [.workspaceOpened(directory.standardizedFileURL)])
        XCTAssertEqual(workspace.children(of: directory).map(\.relative), ["Sources", "compare.go"])
        XCTAssertEqual(workspace.fileIndex.map(\.relative), ["compare.go", "Sources/parser.go", "Sources/partial.go"])
        XCTAssertEqual(workspace.rankedFiles(matching: "PAR").map(\.relative),
                       ["Sources/parser.go", "Sources/partial.go", "compare.go"])
        XCTAssertEqual(workspace.rankedFiles(matching: "sprg").map(\.relative),
                       ["Sources/parser.go", "Sources/partial.go"])
    }
}
