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

    @MainActor
    func testIncrementalIndexTracksRenamedSubtreeAndSkipsExcludedEvents() throws {
        let workspace = WorkspaceService(events: EventBus())
        let before = directory.appendingPathComponent("before", isDirectory: true)
        let after = directory.appendingPathComponent("after", isDirectory: true)
        let excluded = directory.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: false)
        try Data().write(to: before.appendingPathComponent("main.c"))
        workspace.openFolder(directory)
        workspace.refreshFileIndex()
        XCTAssertEqual(workspace.fileIndex.map(\.relative), ["before/main.c"])
        try FileManager.default.moveItem(at: before, to: after)
        let batch = WorkspacePathChanges(root: directory, entries: [before, after, excluded], documents: [before, after])
        XCTAssertEqual(batch.entries.count, 2)
        workspace.refreshFileIndex(for: batch)
        XCTAssertEqual(workspace.rankedFiles(matching: "main").map(\.relative), ["after/main.c"])
        workspace.clearFileIndex()
        workspace.refreshFileIndex(for: batch)
        XCTAssertTrue(workspace.fileIndex.isEmpty)
        workspace.prepareFileIndex()
        XCTAssertEqual(workspace.fileIndex.map(\.relative), ["after/main.c"])
    }

    @MainActor
    func testFileOperationsRefuseOverwriteAndKeepCopyIndependent() throws {
        let workspace = WorkspaceService(events: EventBus())
        workspace.openFolder(directory)
        let folder = try workspace.perform(.newFolder(name: "Sources", in: directory))
        let file = try workspace.perform(.newFile(name: "original.txt", in: folder))
        try Data("sample".utf8).write(to: file)
        XCTAssertThrowsError(try workspace.perform(.newFile(name: "original.txt", in: folder)))
        XCTAssertThrowsError(try workspace.perform(.newFolder(name: "Sources", in: directory)))
        XCTAssertThrowsError(try workspace.perform(.newFile(name: "../escaping", in: folder)))
        XCTAssertThrowsError(try workspace.perform(.newFile(name: " ", in: folder)))
        let copy = try workspace.perform(.duplicate(file, name: "duplicate.txt"))
        XCTAssertThrowsError(try workspace.perform(.rename(file, name: copy.lastPathComponent)))
        let renamed = try workspace.perform(.rename(file, name: "renamed.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: copy), Data("sample".utf8))
        XCTAssertEqual(try Data(contentsOf: renamed), Data("sample".utf8))
    }
}
