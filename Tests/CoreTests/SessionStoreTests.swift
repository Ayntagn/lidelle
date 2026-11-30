import Foundation
import XCTest
import LiteEditCore

final class SessionStoreTests: TemporaryDirectoryTestCase {
    func testActiveFilePathSurvivesUntitledTabsAndAnEarlierDeletedFile() throws {
        try withDefaults { defaults in
            let deleted = directory.appendingPathComponent("deleted.txt")
            let active = directory.appendingPathComponent("active.swift")
            let last = directory.appendingPathComponent("last.go")
            let documents = [Document(fileURL: deleted), Document(), Document(fileURL: active), Document(fileURL: last)]
            let store = SessionStore(defaults: defaults)
            store.save(SessionSnapshot(folder: directory, files: documents.compactMap(\.fileURL),
                                       activeFile: active, cursors: [active.path: 17], windowZoomed: true))

            XCTAssertEqual(defaults.string(forKey: "SessionActiveFilePath"), active.path)
            XCTAssertEqual(defaults.integer(forKey: "SessionActiveIndex"), 1)
            let snapshot = store.load()
            XCTAssertEqual(snapshot.restoredActiveFile(among: [active, last]), active)
            XCTAssertEqual(snapshot.folder, directory)
            XCTAssertEqual(snapshot.files, [deleted, active, last])
            XCTAssertEqual(snapshot.cursors, [active.path: 17])
            XCTAssertTrue(snapshot.windowZoomed)
        }
    }

    func testLegacyIndexUsesSavedOrderBeforeFilteringAndDeletedActiveChoosesNeighbor() throws {
        try withDefaults { defaults in
            let first = directory.appendingPathComponent("first.txt")
            let second = directory.appendingPathComponent("second.swift")
            let third = directory.appendingPathComponent("third.go")
            let fourth = directory.appendingPathComponent("fourth.py")
            defaults.set([first, second, third, fourth].map(\.path), forKey: "SessionFiles")
            defaults.set(1, forKey: "SessionActiveIndex")

            let store = SessionStore(defaults: defaults)
            XCTAssertEqual(store.load().restoredActiveFile(among: [second, third, fourth]), second)
            defaults.set(second.path, forKey: "SessionActiveFilePath")
            XCTAssertEqual(store.load().restoredActiveFile(among: [first, third, fourth]), third)
            XCTAssertEqual(store.load().restoredActiveFile(among: [first]), first)
            XCTAssertNil(store.load().restoredActiveFile(among: []))
        }
    }

    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let name = "LiteEditSessionTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }
}
