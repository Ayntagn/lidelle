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
            .documentOpened(blank.id), .activeDocumentChanged(blank.id),
            .documentClosed(blank.id), .documentOpened(first.id), .activeDocumentChanged(first.id),
            .documentOpened(second.id), .activeDocumentChanged(second.id), .activeDocumentChanged(first.id),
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
        XCTAssertEqual(observed, [.documentContentChanged(id: clean.id, revision: 1)])
        XCTAssertThrowsError(try store.save(id: dirty.id))
        XCTAssertEqual(try Data(contentsOf: dirtyURL), Data("branch B".utf8))
        let copy = directory.appendingPathComponent("recovered.txt")
        try store.save(id: dirty.id, to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), Data("unsaved edits".utf8))
    }
}
