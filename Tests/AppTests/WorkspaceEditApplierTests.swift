@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginLanguageSupport
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
@testable import LiteEditApp
import XCTest

final class WorkspaceEditApplierTests: XCTestCase {
    private let source = "package app\n\nvar message = \"原🙂\"\r\n"

    @MainActor
    func testWorkspaceEditLoadsDeferredGoTabWithItsIdentityAndLeavesDiskUnchanged() async throws {
        let (applier, deferred) = try fixture()
        XCTAssertFalse(deferred.isContentLoaded)
        XCTAssertFalse(LanguageServerManager.supports(deferred))
        let url = try XCTUnwrap(deferred.fileURL)
        let active = applier.documents.activeDocumentID
        let edit = try replacement(in: url)

        let written = try await applier.apply(edit, to: applier.snapshot(), actionName: "Rename") { true }

        let edited = try XCTUnwrap(applier.documents.document(id: deferred.id))
        XCTAssertTrue(edited.isContentLoaded)
        XCTAssertTrue(LanguageServerManager.supports(edited))
        XCTAssertEqual(edited.content, source.replacingOccurrences(of: "原🙂", with: "新"))
        XCTAssertEqual(edited.savedContent, source)
        XCTAssertEqual(edited.revision, 1)
        XCTAssertTrue(edited.isModified)
        XCTAssertEqual(applier.documents.activeDocumentID, active)
        XCTAssertTrue(written.isEmpty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source)
    }

    @MainActor
    func testWorkspaceEditRejectsDiskChangesToDeferredGoTab() async throws {
        let (applier, deferred) = try fixture()
        XCTAssertFalse(deferred.isContentLoaded)
        let url = try XCTUnwrap(deferred.fileURL)
        let snapshot = applier.snapshot()
        let diskContent = source.replacingOccurrences(of: "原🙂", with: "disk")
        try diskContent.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)],
                                              ofItemAtPath: url.path)

        do {
            _ = try await applier.apply(replacement(in: url), to: snapshot, actionName: "Rename") { true }
            XCTFail("Applied an edit after the deferred tab's file changed on disk")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           L10n.format("%@ changed while the language server was preparing the edit. Try again.", url.lastPathComponent))
        }

        let document = try XCTUnwrap(applier.documents.document(id: deferred.id))
        XCTAssertFalse(document.isContentLoaded)
        XCTAssertEqual(document.revision, 0)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), diskContent)
    }

    @MainActor
    private func fixture() throws -> (WorkspaceEditApplier, Document) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let files = (0..<17).map { directory.appendingPathComponent("file\($0).go") }
        let saved = DocumentStore(events: EventBus())
        for url in files {
            try source.write(to: url, atomically: true, encoding: .utf8)
            try saved.openFile(url: url, inNewTab: true)
        }
        let snapshot = SessionSnapshot(folder: directory, files: files, activeFile: files.last, cursors: [:],
                                       windowZoomed: false, layout: saved.makeSessionLayout(caretOffsets: [:]))
        let events = EventBus()
        let restored = DocumentStore(events: events)
        restored.restoreSessionLayout(snapshot)
        let deferred = try XCTUnwrap(restored.documents.first { $0.displayName == "file0.go" })
        let editor = EditorViewController(documents: restored, events: events)
        return (WorkspaceEditApplier(documents: restored, editor: editor), deferred)
    }

    private func replacement(in url: URL) throws -> LSPWorkspaceEdit {
        let range = try XCTUnwrap(LSPRange(utf16Range: (source as NSString).range(of: "原🙂"), in: source))
        let edit = LSPTextEdit(range: range, newText: "新")
        let encoded = try JSONEncoder().encode(["changes": [LSPFileURI.encode(url): [edit]]])
        return try JSONDecoder().decode(LSPWorkspaceEdit.self, from: encoded)
    }
}
