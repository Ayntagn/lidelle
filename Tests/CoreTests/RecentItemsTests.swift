import Foundation
import XCTest
@testable import LiteEditCore

final class RecentItemsTests: TemporaryDirectoryTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "LiteEditTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        try super.tearDownWithError()
    }

    func testReopeningPromotesExistingPathAndPersistsOrder() throws {
        let first = try makeFile("一.swift")
        let second = try makeFile("two.go")
        RecentItems.addFile(first, in: defaults)
        RecentItems.addFile(second, in: defaults)
        RecentItems.addFile(first, in: defaults)

        let reopened = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        XCTAssertEqual(RecentItems.files(in: reopened).map(\.path), [first.path, second.path])
        XCTAssertEqual(reopened.stringArray(forKey: "RecentFiles"), [first.path, second.path])
        XCTAssertTrue(RecentItems.folders(in: reopened).isEmpty)
    }

    func testFilesAndFoldersHaveIndependentLimits() throws {
        let files = try (0..<17).map { try makeFile("file-\($0)") }
        let folders = try (0..<7).map { index in
            let folder = directory.appendingPathComponent("folder-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
        for file in files { RecentItems.addFile(file, in: defaults) }
        for folder in folders { RecentItems.addFolder(folder, in: defaults) }

        XCTAssertEqual(RecentItems.files(in: defaults).map(\.path), files.reversed().prefix(15).map(\.path))
        XCTAssertEqual(RecentItems.folders(in: defaults).map(\.path), folders.reversed().prefix(5).map(\.path))
    }

    func testMissingPathsAreFilteredAndClearRemovesBothLists() throws {
        let file = try makeFile("exists.txt")
        let removed = try makeFile("removed.txt")
        defaults.set([removed.path, file.path], forKey: "RecentFiles")
        defaults.set([directory.path], forKey: "RecentFolders")
        defaults.set("keep", forKey: "OtherSetting")
        try FileManager.default.removeItem(at: removed)

        XCTAssertEqual(RecentItems.files(in: defaults).map(\.path), [file.path])
        XCTAssertEqual(RecentItems.folders(in: defaults).map(\.path), [directory.path])

        RecentItems.clearAll(in: defaults)
        XCTAssertTrue(RecentItems.files(in: defaults).isEmpty)
        XCTAssertTrue(RecentItems.folders(in: defaults).isEmpty)
        XCTAssertNil(defaults.object(forKey: "RecentFiles"))
        XCTAssertNil(defaults.object(forKey: "RecentFolders"))
        XCTAssertEqual(defaults.string(forKey: "OtherSetting"), "keep")
    }

    func testRecentProjectsPromoteAliasesWithoutDuplicatingOrKeepingInvalidFolders() throws {
        let project = directory.appendingPathComponent("project", isDirectory: true)
        let alias = directory.appendingPathComponent("project-link")
        let other = directory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let file = try makeFile("ordinary-file")

        RecentItems.addFolder(project, in: defaults)
        RecentItems.addFolder(other, in: defaults)
        RecentItems.addFolder(alias, in: defaults)
        RecentItems.addFolder(file, in: defaults)
        XCTAssertEqual(RecentItems.folders(in: defaults).map(\.path), [alias.path, other.path])

        let reopened = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        try FileManager.default.removeItem(at: project)
        XCTAssertEqual(RecentItems.folders(in: reopened).map(\.path), [other.path])
    }

    private func makeFile(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }
}
