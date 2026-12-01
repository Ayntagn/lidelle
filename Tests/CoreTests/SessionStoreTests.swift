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

extension SessionStoreTests {
    @MainActor
    func testV2RestoresNestedLayoutWithSharedFilesAndIndependentCarets() async throws {
        let name = "LiteEditSessionTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = SessionStore(defaults: defaults)
        let source = DocumentStore(events: EventBus())
        let goURL = directory.appendingPathComponent("main.go")
        let missingURL = directory.appendingPathComponent("later.txt")
        try "🙂\r\npackage main".write(to: goURL, atomically: true, encoding: .utf8)
        try Data().write(to: missingURL)
        let shared = try source.openFile(url: goURL, inNewTab: true)
        let first = source.paneTree.focusedPaneID
        source.updatePaneTree {
            $0.splitFocused(axis: .sideBySide)
            $0.setRatio(0.4, forSplitAt: [])
        }
        let second = source.paneTree.focusedPaneID
        source.updatePaneTree {
            $0.splitFocused(axis: .stacked)
            $0.setRatio(0.6, forSplitAt: [1])
        }
        let third = source.paneTree.focusedPaneID
        _ = try source.openFile(url: missingURL, inNewTab: true, in: third)
        let firstView = SessionEditorViewState(
            selections: [NSRange(location: 1, length: 2)], affinityUpstream: true,
            horizontalOffset: 24, verticalOffset: 60, scrollAnchor: 3, lineFraction: 0.5, followsCaret: false)

        session.save(SessionSnapshot(
            folder: directory, files: [goURL, missingURL], activeFile: missingURL,
            cursors: [:], windowZoomed: true,
            layout: source.makeSessionLayout(caretOffsets: [first: [shared.id: 1], second: [shared.id: 3],
                                                           third: [shared.id: 99]],
                                             viewStates: [first: [shared.id: firstView]])))
        try FileManager.default.removeItem(at: missingURL)

        let dest = DocumentStore(events: EventBus())
        let restored = session.load()
        var restoredViews: [PaneID: [DocumentID: SessionEditorViewState]] = [:]
        let offsets = dest.restoreSessionLayout(restored, viewStates: { restoredViews = $0 })
        let reopened = try XCTUnwrap(dest.activeDocument)
        XCTAssertNotEqual(reopened.id, shared.id)
        XCTAssertEqual(dest.documents.map(\.fileURL), [goURL])
        XCTAssertEqual(dest.paneTree.allPanes.map(\.id), [first, second, third])
        XCTAssertEqual(dest.paneTree.focusedPaneID, third)
        XCTAssertEqual(dest.paneTree.referenceCount(for: reopened.id), 3)
        XCTAssertEqual(dest.paneTree.allPanes.flatMap(\.tabs).map(\.id),
                       source.paneTree.allPanes.flatMap(\.tabs).filter { $0.documentID == shared.id }.map(\.id))
        XCTAssertEqual(offsets, [first: [reopened.id: 0], second: [reopened.id: 2], third: [reopened.id: 16]])
        XCTAssertEqual(restoredViews, [first: [reopened.id: SessionEditorViewState(
            selections: [NSRange(location: 0, length: 2)], affinityUpstream: true,
            horizontalOffset: 24, verticalOffset: 60, scrollAnchor: 2, lineFraction: 0.5, followsCaret: false)]])
        XCTAssertTrue(restored.windowZoomed)
        XCTAssertEqual(restored.folder, directory)
        guard case let .split(.sideBySide, horizontal, children) = dest.paneTree.root,
              case let .split(.stacked, vertical, _) = children[1] else {
            return XCTFail("Expected both saved split axes")
        }
        XCTAssertEqual(horizontal, 0.4)
        XCTAssertEqual(vertical, 0.6)
    }

    @MainActor
    func testV2PrunesAnEmptyBranchAndSelectsNearestPersistedPane() async throws {
        let source = DocumentStore(events: EventBus())
        let surviving = directory.appendingPathComponent("surviving.txt")
        let missing = directory.appendingPathComponent("missing.txt")
        try Data().write(to: surviving)
        try Data().write(to: missing)
        let kept = try source.openFile(url: surviving, inNewTab: true)
        let first = source.paneTree.focusedPaneID
        source.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let second = source.paneTree.focusedPaneID
        _ = try source.openFile(url: missing, inNewTab: true)
        source.closeDocument(id: kept.id, in: second)
        let snapshot = SessionSnapshot(folder: directory, files: [surviving, missing], activeFile: missing,
                                       cursors: [:], windowZoomed: false,
                                       layout: source.makeSessionLayout(caretOffsets: [:]))
        try FileManager.default.removeItem(at: missing)

        let dest = DocumentStore(events: EventBus())
        dest.restoreSessionLayout(snapshot)
        XCTAssertEqual(dest.paneTree.allPanes.map(\.id), [first])
        XCTAssertEqual(dest.paneTree.focusedPaneID, first)
        XCTAssertEqual(dest.activeDocument?.fileURL, surviving)
    }

    @MainActor
    func testV1MissingActiveFileMigratesToOnePaneWithLegacyCarets() async throws {
        let name = "LiteEditSessionTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let left = directory.appendingPathComponent("left.txt")
        let missing = directory.appendingPathComponent("missing.txt")
        let right = directory.appendingPathComponent("right.txt")
        try "left".write(to: left, atomically: true, encoding: .utf8)
        try "right".write(to: right, atomically: true, encoding: .utf8)
        defaults.set([left.path, missing.path, right.path], forKey: "SessionFiles")
        defaults.set(1, forKey: "SessionActiveIndex")
        defaults.set([left.path: 2, right.path: 3], forKey: "SessionCursors")

        let store = DocumentStore(events: EventBus())
        let starter = store.newDocument()
        let offsets = store.restoreSessionLayout(SessionStore(defaults: defaults).load())
        let pane = store.paneTree.focusedPane
        XCTAssertEqual(store.paneTree.allPanes.count, 1)
        XCTAssertEqual(pane.tabs.compactMap { store.document(id: $0.documentID)?.fileURL }, [left, right])
        XCTAssertNil(store.document(id: starter.id))
        XCTAssertEqual(store.activeDocument?.fileURL, right)
        XCTAssertEqual(offsets[pane.id]?[pane.tabs[0].documentID], 2)
        XCTAssertEqual(offsets[pane.id]?[pane.tabs[1].documentID], 3)
    }

    @MainActor
    func testInvalidV2BranchFallsBackToLegacyFileOrder() async throws {
        let name = "LiteEditSessionTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = SessionStore(defaults: defaults)
        let source = DocumentStore(events: EventBus())
        let file = directory.appendingPathComponent("shared.txt")
        try "shared".write(to: file, atomically: true, encoding: .utf8)
        try source.openFile(url: file, inNewTab: true)
        source.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        session.save(SessionSnapshot(folder: directory, files: [file], activeFile: file,
                                     cursors: [file.path: 3], windowZoomed: false,
                                     layout: source.makeSessionLayout(caretOffsets: [:])))
        let key = "SessionSnapshot"
        let data = try XCTUnwrap(defaults.data(forKey: key))
        let propertyList = try PropertyListSerialization.propertyList(from: data, format: nil)
        var envelope = try XCTUnwrap(propertyList as? [String: Any])
        var snapshot = try XCTUnwrap(envelope["snapshot"] as? [String: Any])
        var layout = try XCTUnwrap(snapshot["layout"] as? [String: Any])
        var nodes = try XCTUnwrap(layout["nodes"] as? [[String: Any]])

        // Referring to child 0 twice would duplicate the same pane in the live tree.
        var branch = try XCTUnwrap(nodes.last?["split"] as? [String: Any])
        branch["children"] = [0, 0]
        nodes[nodes.count - 1]["split"] = branch
        layout["nodes"] = nodes
        snapshot["layout"] = layout
        envelope["snapshot"] = snapshot
        let corrupted = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
        defaults.set(corrupted, forKey: key)

        let dest = DocumentStore(events: EventBus())
        let offsets = dest.restoreSessionLayout(session.load())
        let document = try XCTUnwrap(dest.activeDocument)
        XCTAssertEqual(dest.paneTree.allPanes.count, 1)
        XCTAssertEqual(document.fileURL, file)
        XCTAssertEqual(offsets[dest.paneTree.focusedPaneID]?[document.id], 3)
    }

    @MainActor
    func testLargeV2SessionLoadsVisibleFilesAndDefersSharedInactiveContent() async throws {
        let session = try makeLargeSession()
        let events = EventBus()
        let restored = DocumentStore(events: events)
        var opened: [DocumentID] = []
        events.subscribe { if case let .documentOpened(id) = $0 { opened.append(id) } }
        let offsets = restored.restoreSessionLayout(session.snapshot)

        let shared = try XCTUnwrap(restored.documents.first { $0.fileURL == session.files[0] })
        XCTAssertFalse(shared.isContentLoaded)
        XCTAssertEqual(restored.paneTree.referenceCount(for: shared.id), 2)
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(restored.documents.filter(\.isContentLoaded).compactMap(\.fileURL),
                       [session.files[1], session.files[16]])
        XCTAssertEqual(offsets[session.panes[0]]?[shared.id], 3)
        XCTAssertEqual(offsets[session.panes[1]]?[shared.id], 5)
        XCTAssertFalse(restored.updateContent(id: shared.id, content: "premature edit", baseRevision: 0))

        try "on disk after restoration".write(to: session.files[0], atomically: true, encoding: .utf8)
        restored.selectDocument(id: shared.id, in: session.panes[1])
        XCTAssertEqual(restored.activeDocumentID, shared.id)
        XCTAssertEqual(restored.activeDocument?.content, "on disk after restoration")
        XCTAssertEqual(restored.activeDocument?.revision, 0)
        XCTAssertEqual(restored.activeDocument?.isModified, false)
        XCTAssertEqual(opened.filter { $0 == shared.id }.count, 1)
        XCTAssertTrue(restored.document(id: shared.id)?.isContentLoaded == true)
        restored.selectDocument(id: shared.id, in: session.panes[0])
        XCTAssertEqual(opened.filter { $0 == shared.id }.count, 1)
    }

    @MainActor
    func testNineTabSessionOnlyLoadsVisibleBuffersInBothFormats() async throws {
        let source = DocumentStore(events: EventBus())
        let files = (0..<9).map { directory.appendingPathComponent("tab-\($0).go") }
        for file in files {
            try "package test\n".write(to: file, atomically: true, encoding: .utf8)
            try source.openFile(url: file, inNewTab: true)
        }
        let first = try XCTUnwrap(source.documents.first)
        let active = try XCTUnwrap(source.activeDocument)
        let layout = source.makeSessionLayout(caretOffsets: [source.paneTree.focusedPaneID: [first.id: 2, active.id: 3]])
        for savedLayout in [layout, nil] {
            let snapshot = SessionSnapshot(folder: directory, files: files, activeFile: files.last,
                                           cursors: [files[0].path: 2, files[8].path: 3], windowZoomed: false,
                                           layout: savedLayout)
            let events = EventBus()
            let restored = DocumentStore(events: events)
            var opened: [DocumentID] = []
            events.subscribe { if case let .documentOpened(id) = $0 { opened.append(id) } }
            let carets = restored.restoreSessionLayout(snapshot)
            let inactive = try XCTUnwrap(restored.documents.first)
            let visible = try XCTUnwrap(restored.activeDocument)
            XCTAssertEqual(restored.documents.map(\.fileURL), files)
            XCTAssertEqual(restored.documents.filter(\.isContentLoaded).map(\.id), [visible.id])
            XCTAssertEqual(opened, [visible.id])
            XCTAssertEqual(carets[restored.paneTree.focusedPaneID], [inactive.id: 2, visible.id: 3])

            restored.selectDocument(id: inactive.id)
            XCTAssertEqual(restored.activeDocument?.content, "package test\n")
            XCTAssertEqual(opened, [visible.id, inactive.id])
        }
    }

    @MainActor
    func testUnreadableDeferredSelectionPrunesSharedTabsAndKeepsDirtyBuffer() async throws {
        let session = try makeLargeSession()
        let restored = DocumentStore(events: EventBus())
        restored.restoreSessionLayout(session.snapshot)
        let shared = try XCTUnwrap(restored.documents.first { $0.fileURL == session.files[0] })
        let active = try XCTUnwrap(restored.activeDocument)
        restored.updateContent(id: active.id, content: "unsaved")
        try FileManager.default.removeItem(at: session.files[0])

        restored.selectDocument(id: shared.id, in: session.panes[1])

        XCTAssertNil(restored.document(id: shared.id))
        XCTAssertEqual(restored.paneTree.referenceCount(for: shared.id), 0)
        XCTAssertEqual(restored.activeDocumentID, active.id)
        XCTAssertEqual(restored.activeDocument?.content, "unsaved")
        XCTAssertTrue(restored.activeDocument?.isModified == true)
    }

    @MainActor
    private func makeLargeSession() throws -> (snapshot: SessionSnapshot, files: [URL], panes: [PaneID]) {
        let source = DocumentStore(events: EventBus())
        let files = (0...16).map { directory.appendingPathComponent("file-\($0).txt") }
        for file in files {
            try "disk text".write(to: file, atomically: true, encoding: .utf8)
            try source.openFile(url: file, inNewTab: true)
        }
        let firstPane = source.paneTree.focusedPaneID
        source.updatePaneTree { $0.splitFocused(axis: .sideBySide) }
        let secondPane = source.paneTree.focusedPaneID
        let shared = try source.openFile(url: files[0], inNewTab: true)
        try source.openFile(url: files[1], inNewTab: true)
        let layout = source.makeSessionLayout(caretOffsets: [firstPane: [shared.id: 3], secondPane: [shared.id: 5]])
        return (SessionSnapshot(folder: directory, files: files, activeFile: files[1],
                                cursors: [:], windowZoomed: false, layout: layout), files, [firstPane, secondPane])
    }
}
