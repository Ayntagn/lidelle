import Foundation
import LiteEditCore
import XCTest

final class WorkspaceReplaceServiceTests: TemporaryDirectoryTestCase {
    private let service = WorkspaceReplaceService()

    func testLiteralPreviewUsesWholeWordsCaseAndUTF16Ranges() async throws {
        try write("🪶 cat bobcat CAT cat_ cat\r\n", to: "animals.txt")
        let plan = try await service.preview(root: directory, query: "cat", replacement: "$1",
                                             caseSensitive: true, wholeWord: true)

        let file = try XCTUnwrap(plan.files.first)
        XCTAssertEqual(file.matchCount, 2)
        XCTAssertEqual(file.lines, [.init(lineNumber: 1, before: "🪶 cat bobcat CAT cat_ cat",
                                          after: "🪶 $1 bobcat CAT cat_ $1",
                                          ranges: [NSRange(location: 3, length: 3), NSRange(location: 23, length: 3)])])
    }

    @MainActor
    func testRegexCapturesAreExpandedAndOnlyIncludedFilesAreWritten() async throws {
        let changed = try write("\u{FEFF}cat 12\r\n", to: "included.txt")
        let excluded = try write("cat 99\n", to: "excluded.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: changed.path)
        let plan = try await service.preview(root: directory, query: #"([a-z]+) (\d+)"#,
                                             replacement: "$2/$1", useRegex: true)
        let writes = try service.apply(plan, including: [changed], documents: DocumentStore(events: EventBus())) { edits in
            XCTAssertTrue(edits.isEmpty)
        }

        XCTAssertEqual(writes, [changed.standardizedFileURL])
        XCTAssertEqual(try Data(contentsOf: changed), Data("\u{FEFF}12/cat\r\n".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: changed.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o751)
        XCTAssertEqual(try String(contentsOf: excluded, encoding: .utf8), "cat 99\n")
    }

    @MainActor
    func testOpeningAFileAfterPreviewRejectsDiskWriteIntoTheNewBuffer() async throws {
        let url = try write("cat\n", to: "file.txt")
        let documents = DocumentStore(events: EventBus())
        let plan = try await service.preview(root: directory, query: "cat", replacement: "dog")
        let opened = try documents.openFile(url: url, inNewTab: true)

        XCTAssertThrowsError(try service.apply(plan, including: [url], documents: documents) { _ in
            XCTFail("A disk snapshot cannot be applied to a newly opened buffer")
        }) { error in
            XCTAssertEqual(error as? WorkspaceReplaceError, .stale("file.txt"))
        }
        XCTAssertEqual(documents.document(id: opened.id)?.content, "cat\n")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "cat\n")
    }

    @MainActor
    func testExternalDirectorySymlinkCannotRedirectAReplacement() async throws {
        let root = directory.appendingPathComponent("project")
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let url = nested.appendingPathComponent("file.txt")
        try "cat".write(to: url, atomically: true, encoding: .utf8)
        let plan = try await service.preview(root: root, query: "cat", replacement: "dog")
        let outside = directory.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: nested, to: outside)
        try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: outside)

        XCTAssertThrowsError(try service.apply(plan, including: [url], documents: DocumentStore(events: EventBus())) { _ in
            XCTFail("A file beneath a substituted symlink cannot be written")
        }) { error in
            XCTAssertEqual(error as? WorkspaceReplaceError, .stale("nested/file.txt"))
        }
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("file.txt"), encoding: .utf8), "cat")
    }

    @MainActor
    func testRestoredBackgroundTabIsEditedByItsOriginalIdentity() async throws {
        let original = DocumentStore(events: EventBus())
        let target = try write("cat\n", to: "background.txt")
        var files = [target]
        files += try (1...16).map { index in try write("unrelated", to: "file\(index).txt") }
        for url in files { try original.openFile(url: url, inNewTab: true) }
        let session = SessionSnapshot(folder: directory, files: files, activeFile: files.last, cursors: [:],
                                      windowZoomed: false, layout: original.makeSessionLayout(caretOffsets: [:]))
        let restored = DocumentStore(events: EventBus())
        restored.restoreSessionLayout(session)
        let background = try XCTUnwrap(restored.documents.first { $0.fileURL == target })
        let active = restored.activeDocumentID
        XCTAssertFalse(background.isContentLoaded)
        let plan = try await service.preview(root: directory, query: "cat", replacement: "dog",
                                             openDocuments: restored.documents)

        let written = try service.apply(plan, including: [target], documents: restored) { edits in
            let buffer = try XCTUnwrap(edits.first)
            XCTAssertEqual(buffer.documentID, background.id)
            XCTAssertEqual(buffer.edits.map(\.range), [NSRange(location: 0, length: 3)])
            XCTAssertEqual(buffer.edits.map(\.newText), ["dog"])
            XCTAssertTrue(restored.updateContent(id: buffer.documentID, content: "dog\n", baseRevision: buffer.revision))
        }

        XCTAssertEqual(written, [])
        XCTAssertEqual(restored.activeDocumentID, active)
        XCTAssertEqual(restored.document(id: background.id)?.content, "dog\n")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "cat\n")
    }

    func testInvalidCaptureReferenceIsRejectedDuringPreview() async throws {
        try write("cat 12", to: "included.txt")
        do {
            _ = try await service.preview(root: directory, query: #"(cat) \d+"#,
                                          replacement: "$2", useRegex: true)
            XCTFail("An out-of-range capture reference must be reported")
        } catch let error as WorkspaceReplaceError {
            XCTAssertEqual(error, .invalidCaptureReference("$2"))
        }
    }

    @MainActor
    func testAnyStaleDiskSnapshotAbortsAllSelectedWrites() async throws {
        let first = try write("cat\n", to: "a.txt")
        let second = try write("cat\n", to: "b.txt")
        let plan = try await service.preview(root: directory, query: "cat", replacement: "dog")
        let attributes = try FileManager.default.attributesOfItem(atPath: second.path)
        let modificationDate = try XCTUnwrap(attributes[.modificationDate])
        try "rat\n".write(to: second, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: second.path)

        XCTAssertThrowsError(try service.apply(plan, including: [first, second],
                                               documents: DocumentStore(events: EventBus())) { _ in
            XCTFail("A stale preview should not reach the editor")
        }) { error in
            XCTAssertEqual(error as? WorkspaceReplaceError, .stale("b.txt"))
        }
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "cat\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "rat\n")
    }

    @MainActor
    func testPreviewUsesUnsavedBuffersAndRevisionMismatchAbortsDiskWrites() async throws {
        let closed = try write("cat\n", to: "a.txt")
        let opened = try write("rabbit\n", to: "b.txt")
        let documents = DocumentStore(events: EventBus())
        let document = try documents.openFile(url: opened, inNewTab: true)
        documents.updateContent(id: document.id, content: "cat cat\n")
        let plan = try await service.preview(root: directory, query: "cat", replacement: "dog",
                                             openDocuments: documents.documents)
        XCTAssertEqual(plan.files.map(\.matchCount), [1, 2])
        XCTAssertEqual(plan.files.last?.lines.first?.before, "cat cat")

        documents.updateContent(id: document.id, content: "cat fox\n")
        XCTAssertThrowsError(try service.apply(plan, including: [closed, opened], documents: documents) { _ in
            XCTFail("A stale preview should not reach the editor")
        }) { error in
            XCTAssertEqual(error as? WorkspaceReplaceError, .stale("b.txt"))
        }
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), "cat\n")
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "rabbit\n")
        XCTAssertEqual(documents.document(id: document.id)?.content, "cat fox\n")
    }

    @MainActor
    func testRollbackRestoresClosedFilesIfBufferBatchCannotBegin() async throws {
        let closed = try write("cat\n", to: "a.txt")
        let opened = try write("cat\n", to: "b.txt")
        let documents = DocumentStore(events: EventBus())
        let document = try documents.openFile(url: opened, inNewTab: true)
        let plan = try await service.preview(root: directory, query: "cat", replacement: "dog",
                                             openDocuments: documents.documents)

        XCTAssertThrowsError(try service.apply(plan, including: [closed, opened], documents: documents) { edits in
            XCTAssertEqual(edits.map(\.documentID), [document.id])
            throw WorkspaceReplaceError.stale("b.txt")
        })
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), "cat\n")
        XCTAssertEqual(documents.document(id: document.id)?.content, "cat\n")
    }

    func testPreviewObservesTaskCancellation() async throws {
        let root = try XCTUnwrap(directory)
        let service = self.service
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.preview(root: root, query: "cat", replacement: "dog")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled preview produced a plan")
        } catch is CancellationError {}
    }

    @discardableResult
    private func write(_ text: String, to name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
