import Foundation
import XCTest
import LiteEditCore

final class DocumentStoreTests: TemporaryDirectoryTestCase {
    @MainActor
    func testOpenReusesCleanUntitledAndSelectsAlreadyOpenFiles() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        var observed: [EditorEvent] = []
        events.subscribe { observed.append($0) }
        let blank = store.newDocument()
        let url = directory.appendingPathComponent("first.swift")
        try "let x = 1".write(to: url, atomically: true, encoding: .utf8)

        let first = try store.openFile(url: url, inNewTab: false)
        XCTAssertEqual(store.documents.map(\.id), [first.id])
        XCTAssertNil(store.document(id: blank.id))
        let second = store.newDocument()
        XCTAssertEqual(try store.openFile(url: url, inNewTab: true).id, first.id)
        XCTAssertEqual(store.documents.map(\.id), [first.id, second.id])
        XCTAssertEqual(store.activeDocumentID, first.id)
        XCTAssertEqual(observed, [
            .documentOpened(blank.id), .paneLayoutChanged, .activeDocumentChanged(blank.id),
            .documentClosed(blank.id), .documentOpened(first.id), .paneLayoutChanged, .activeDocumentChanged(first.id),
            .documentOpened(second.id), .paneLayoutChanged, .activeDocumentChanged(second.id),
            .paneLayoutChanged, .activeDocumentChanged(first.id),
        ])
    }

    @MainActor
    func testClosingInactiveDocumentKeepsSelectionAndClosingActiveChoosesNeighbor() async throws {
        let store = DocumentStore(events: EventBus())
        let first = store.newDocument()
        let middle = store.newDocument()
        let last = store.newDocument()
        store.selectDocument(id: middle.id)

        store.closeDocument(id: first.id)
        XCTAssertEqual(store.activeDocumentID, middle.id)
        store.closeDocument(id: middle.id)
        XCTAssertEqual(store.activeDocumentID, last.id)
        store.closeDocument(id: last.id)
        XCTAssertNil(store.activeDocumentID)
        XCTAssertTrue(store.documents.isEmpty)
    }

    @MainActor
    func testFailedSaveAsKeepsBothTabsAndEmitsNoSaveEvent() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let untitled = store.newDocument()
        let active = store.newDocument()
        var observed: [EditorEvent] = []
        events.subscribe { observed.append($0) }
        try store.save(id: untitled.id, to: directory.appendingPathComponent("before.txt"))
        observed.removeAll()
        store.updateContent(id: untitled.id, content: "let value = 12")
        store.updateContent(id: untitled.id, content: "let value = 12")
        let missing = directory.appendingPathComponent("missing/after.swift")

        XCTAssertThrowsError(try store.save(id: untitled.id, to: missing))
        let unchanged = try XCTUnwrap(store.document(id: untitled.id))
        XCTAssertEqual(unchanged.fileURL?.lastPathComponent, "before.txt")
        XCTAssertEqual(unchanged.language, .plainText)
        XCTAssertEqual(unchanged.content, "let value = 12")
        XCTAssertEqual(unchanged.savedContent, "")
        XCTAssertEqual(unchanged.revision, 1)
        XCTAssertTrue(unchanged.isModified)
        XCTAssertEqual(store.activeDocumentID, active.id)
        XCTAssertEqual(observed, [.documentContentChanged(id: untitled.id, revision: 1)])

        let valid = directory.appendingPathComponent("after.swift")
        try store.save(id: untitled.id, to: valid)
        XCTAssertEqual(observed.last, .documentSaved(id: untitled.id, url: valid, languageChanged: true))
        XCTAssertEqual(try String(contentsOf: valid, encoding: .utf8), "let value = 12")
    }

    @MainActor
    func testOpenFailureAndExplorerOpenKeepModifiedUntitled() async throws {
        let store = DocumentStore(events: EventBus())
        let dirty = store.newDocument()
        store.updateContent(id: dirty.id, content: "work")
        let file = directory.appendingPathComponent("file.go")
        XCTAssertThrowsError(try store.openFile(url: file, inNewTab: false))
        XCTAssertEqual(store.activeDocumentID, dirty.id)
        XCTAssertEqual(store.documents.map(\.id), [dirty.id])

        try Data().write(to: file)
        let opened = try store.openFile(url: file, inNewTab: false)
        XCTAssertEqual(store.documents.map(\.id), [dirty.id, opened.id])
        XCTAssertEqual(store.activeDocumentID, opened.id)
    }

    @MainActor
    func testDiskChangeRefreshesCleanTabsAndProtectsDirtyBuffers() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let cleanURL = directory.appendingPathComponent("clean.txt")
        let dirtyURL = directory.appendingPathComponent("dirty.txt")
        try Data("branch A".utf8).write(to: cleanURL)
        try Data("branch A".utf8).write(to: dirtyURL)
        let clean = try store.openFile(url: cleanURL, inNewTab: true)
        let dirty = try store.openFile(url: dirtyURL, inNewTab: true)
        store.updateContent(id: dirty.id, content: "unsaved edits")
        var observed: [EditorEvent] = []
        events.subscribe { observed.append($0) }

        try await store.performDiskChange(in: directory) {
            XCTAssertThrowsError(try store.save(id: dirty.id))
            try Data("branch B".utf8).write(to: cleanURL)
            try Data("branch B".utf8).write(to: dirtyURL)
        }

        XCTAssertEqual(store.documents.map(\.id), [clean.id, dirty.id])
        XCTAssertEqual(store.activeDocumentID, dirty.id)
        XCTAssertEqual(store.document(id: clean.id)?.content, "branch B")
        XCTAssertEqual(store.document(id: clean.id)?.savedContent, "branch B")
        XCTAssertEqual(store.document(id: clean.id)?.isModified, false)
        XCTAssertEqual(store.document(id: dirty.id)?.content, "unsaved edits")
        XCTAssertEqual(store.document(id: dirty.id)?.isModified, true)
        XCTAssertEqual(observed, [.documentContentChanged(id: clean.id, revision: 1), .documentDiskStateChanged(dirty.id)])
        XCTAssertThrowsError(try store.save(id: dirty.id))
        XCTAssertEqual(try Data(contentsOf: dirtyURL), Data("branch B".utf8))
        let copy = directory.appendingPathComponent("recovered.txt")
        try store.save(id: dirty.id, to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), Data("unsaved edits".utf8))
    }
}

extension DocumentStoreTests {
    @MainActor
    func testExternalConflictActionsAndDeletionPreserveBuffer() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let url = directory.appendingPathComponent("watched.txt")
        try Data("base".utf8).write(to: url)
        let id = try store.openFile(url: url, inNewTab: true).id
        store.updateContent(id: id, content: "local")
        try Data("on disk".utf8).write(to: url)
        await store.refreshFileFromDisk(id: id)
        XCTAssertEqual(store.document(id: id)?.diskState, .changed)
        XCTAssertEqual(store.document(id: id)?.content, "local")
        XCTAssertEqual(store.document(id: id)?.diskComparisonContent, "on disk")
        store.resolveDiskChange(id: id, keepingLocal: true)
        XCTAssertEqual(store.document(id: id)?.diskState, .current)
        XCTAssertTrue(store.document(id: id)?.isModified == true)

        try Data("new disk".utf8).write(to: url)
        XCTAssertThrowsError(try store.save(id: id))
        XCTAssertEqual(store.document(id: id)?.diskState, .changed)
        store.resolveDiskChange(id: id, keepingLocal: false)
        XCTAssertEqual(store.document(id: id)?.content, "new disk")
        XCTAssertEqual(store.document(id: id)?.isModified, false)

        try FileManager.default.removeItem(at: url)
        await store.refreshFileFromDisk(id: id)
        XCTAssertEqual(store.document(id: id)?.diskState, .missing)
        XCTAssertEqual(store.document(id: id)?.content, "new disk")
        try store.save(id: id)
        XCTAssertEqual(store.document(id: id)?.diskState, .current)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new disk")
    }

    @MainActor
    func testUncommittedInputProtectsOtherwiseCleanBufferDuringReload() async throws {
        let store = DocumentStore(events: EventBus())
        let url = directory.appendingPathComponent("composing.txt")
        try Data("original".utf8).write(to: url)
        let id = try store.openFile(url: url, inNewTab: true).id
        store.hasUncommittedInput = { $0 == id }
        try Data("updated".utf8).write(to: url)
        await store.refreshFileFromDisk(id: id)
        XCTAssertEqual(store.document(id: id)?.diskState, .changed)
        XCTAssertEqual(store.document(id: id)?.content, "original")
        XCTAssertEqual(store.document(id: id)?.revision, 0)
    }
}

extension DocumentStoreTests {
    @MainActor
    func testSharedFileUsesOneRevisionAndRemainsOpenUntilFinalReferenceCloses() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let url = directory.appendingPathComponent("shared.go")
        try "package main\n".write(to: url, atomically: true, encoding: .utf8)
        var observed: [EditorEvent] = []
        events.subscribe { observed.append($0) }

        let originalPane = store.paneTree.focusedPaneID
        let opened = try store.openFile(url: url, inNewTab: true)
        store.updatePaneTree { $0.splitFocused(axis: .stacked) }
        let sibling = store.paneTree.focusedPaneID
        XCTAssertNotEqual(sibling, originalPane)
        XCTAssertEqual(store.paneTree.referenceCount(for: opened.id), 2)
        XCTAssertEqual(try store.openFile(url: url, inNewTab: true, in: sibling).id, opened.id)
        XCTAssertTrue(store.updateContent(id: opened.id, content: "package main\n// live", baseRevision: 0))
        XCTAssertFalse(store.updateContent(id: opened.id, content: "stale", baseRevision: 0))
        XCTAssertEqual(store.document(id: opened.id)?.content, "package main\n// live")
        XCTAssertEqual(store.documents.map(\.id), [opened.id])

        store.closeDocument(id: opened.id, in: sibling)
        XCTAssertEqual(store.activeDocumentID, opened.id)
        XCTAssertEqual(store.paneTree.focusedPaneID, originalPane)
        XCTAssertFalse(observed.contains(.documentClosed(opened.id)))
        store.closeDocument(id: opened.id)
        XCTAssertNil(store.document(id: opened.id))
        XCTAssertEqual(observed.filter { $0 == .documentOpened(opened.id) }.count, 1)
        XCTAssertEqual(observed.filter { $0 == .documentClosed(opened.id) }.count, 1)
        XCTAssertEqual(observed.filter { $0 == .documentContentChanged(id: opened.id, revision: 1) }.count, 1)
        XCTAssertEqual(observed.filter { $0 == .activeDocumentChanged(opened.id) }.count, 1)
        XCTAssertTrue(observed.contains(.paneFocusChanged(paneID: sibling, documentID: opened.id)))
        XCTAssertTrue(observed.contains(.paneFocusChanged(paneID: originalPane, documentID: opened.id)))
    }

    @MainActor
    func testSaveAsUpdatesSharedIdentityAndRejectsAnotherOpenDestination() async throws {
        let events = EventBus()
        let store = DocumentStore(events: events)
        let text = directory.appendingPathComponent("shared.txt")
        try "original".write(to: text, atomically: true, encoding: .utf8)
        let document = try store.openFile(url: text, inNewTab: true)
        store.updatePaneTree { $0.splitFocused(axis: .stacked) }
        let savedURL = directory.appendingPathComponent("shared.go")
        try store.save(id: document.id, to: savedURL)
        XCTAssertEqual(store.document(id: document.id)?.fileURL, savedURL)
        XCTAssertEqual(store.document(id: document.id)?.language, .go)
        XCTAssertEqual(store.paneTree.referenceCount(for: document.id), 2)

        let distinct = try store.openFile(url: text, inNewTab: true)
        store.updateContent(id: document.id, content: "edited")
        XCTAssertThrowsError(try store.save(id: document.id, to: text))
        XCTAssertEqual(store.document(id: distinct.id)?.fileURL, text)
        XCTAssertEqual(store.document(id: document.id)?.fileURL, savedURL)
        XCTAssertEqual(try String(contentsOf: text, encoding: .utf8), "original")
    }
}
