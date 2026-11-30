import Foundation
import LiteEditCore
import XCTest

final class RecentTabTests: TemporaryDirectoryTestCase {
    func testRecencyTracksSelectionAndFocusAcrossPanesAndSurvivesMoves() throws {
        var tree = EditorPaneTree()
        let left = tree.focusedPaneID
        let first = tree.openDocument(DocumentID(), in: nil, inNewTab: true) { _ in false }
        let second = tree.openDocument(DocumentID(), in: nil, inNewTab: true) { _ in false }
        tree.selectTab(first, in: left)
        let right = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let splitTab = try XCTUnwrap(tree.focusedPane.activeTabID)
        let third = tree.openDocument(DocumentID(), in: nil, inNewTab: true) { _ in false }
        tree.focusPane(left)
        XCTAssertEqual(tree.recentTabs().map(\.tab.id), [first, third, splitTab, second])
        XCTAssertEqual(tree.recentTabs(in: right).map(\.tab.id), [third, splitTab])

        tree.moveTab(second, from: left, to: right, at: 0, copy: false)
        XCTAssertEqual(tree.recentTabs().map(\.tab.id), [second, first, third, splitTab])
        XCTAssertEqual(tree.recentTabs().first?.paneID, right)

        tree.closeTab(third, in: right)
        tree.closePane(left)
        XCTAssertEqual(tree.recentTabs().map(\.tab.id), [second, splitTab])
    }

    func testMergingDuplicateTabsKeepsMostRecentVisitOfSurvivingTab() throws {
        var tree = EditorPaneTree()
        let left = tree.focusedPaneID
        let shared = tree.openDocument(DocumentID(), in: nil, inNewTab: true) { _ in false }
        let right = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let copy = try XCTUnwrap(tree.focusedPane.activeTabID)
        let rightOnly = tree.openDocument(DocumentID(), in: right, inNewTab: true) { _ in false }
        tree.focusPane(left)
        let leftOnly = tree.openDocument(DocumentID(), in: left, inNewTab: true) { _ in false }
        tree.selectTab(shared, in: left)
        tree.focusPane(right)
        XCTAssertEqual(tree.recentTabs().map(\.tab.id), [rightOnly, shared, leftOnly, copy])

        tree.mergeAllPanes()
        XCTAssertEqual(tree.recentTabs().map(\.tab.id), [rightOnly, copy, leftOnly])
    }

    @MainActor
    func testRecencyPersistsAcrossSessionRestoreAndSkipsMissingTabs() async throws {
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let sessions = SessionStore(defaults: defaults)
        let urls = try ["first.swift", "second.swift", "third.swift"].map { name in
            let url = directory.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let source = DocumentStore(events: EventBus())
        let opened = try urls.map { try source.openFile(url: $0, inNewTab: true) }
        source.selectDocument(id: opened[0].id)
        let sourceOrder = source.paneTree.recentTabs().map(\.tab.id)
        let layout = source.makeSessionLayout(caretOffsets: [:])
        sessions.save(SessionSnapshot(folder: directory, files: urls, activeFile: urls[0],
                                      cursors: [:], windowZoomed: false, layout: layout))
        try FileManager.default.removeItem(at: urls[2])

        let restored = DocumentStore(events: EventBus())
        restored.restoreSessionLayout(sessions.load())
        XCTAssertEqual(restored.paneTree.recentTabs().map(\.tab.id), [sourceOrder[0], sourceOrder[2]])
        XCTAssertEqual(restored.activeDocument?.fileURL, urls[0])
    }
}
