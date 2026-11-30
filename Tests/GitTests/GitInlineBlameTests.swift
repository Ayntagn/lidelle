import Foundation
import LiteEditCore
import LiteEditGit
import XCTest

final class GitInlineBlameTests: XCTestCase {
    func testSavedLineMappingRejectsEditsAndTracksShiftedLines() {
        var document = Document(content: "first\nsecond\nthird\n")
        document.updateContent("first\ninserted\nchanged second\nthird\n")
        XCTAssertEqual(GitInlineBlameCache.savedLine(in: document, range: NSRange(location: 0, length: 6), line: 1), 1)
        XCTAssertNil(GitInlineBlameCache.savedLine(in: document, range: NSRange(location: 15, length: 15), line: 3))
        XCTAssertEqual(GitInlineBlameCache.savedLine(in: document, range: NSRange(location: 30, length: 6), line: 4), 3)

        var duplicate = Document(content: "same\nsame\n")
        duplicate.updateContent("same\n")
        XCTAssertNil(GitInlineBlameCache.savedLine(in: duplicate, range: NSRange(location: 0, length: 5), line: 1))
    }

    func testCacheUsesSavedRevisionAndGitHead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("InlineBlame-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = root.appendingPathComponent(".git/inline-blame-test.log")
        let runner = GitCommandRunner()
        _ = try await runner.run(["init", "-q"], cwd: root)
        _ = try await runner.run(["config", "user.name", "Blame Fixture"], cwd: root)
        _ = try await runner.run(["config", "user.email", "blame@example.invalid"], cwd: root)
        let file = root.appendingPathComponent("code.txt")
        try "original\n".write(to: file, atomically: true, encoding: .utf8)
        let traced = GitCommandRunner(environment: ["GIT_TRACE": trace.path])
        let discovered = try await GitRepository.discover(at: root, runner: traced)
        let repository = try XCTUnwrap(discovered)
        try await repository.stageAll()
        try await repository.commit(message: "Original")
        var document = try Document.open(url: file)
        let cache = GitInlineBlameCache()
        let original = try await cache.line(for: document, number: 1, in: repository)
        let cached = try await cache.line(for: document, number: 1, in: repository)
        XCTAssertEqual(original?.summary, "Original")
        XCTAssertEqual(cached, original)
        let firstTrace = try String(contentsOf: trace, encoding: .utf8)
        XCTAssertEqual(firstTrace.split(separator: "\n").filter { $0.contains("blame --line-porcelain") }.count, 1)

        document.updateContent("changed\n")
        try document.save()
        let uncommitted = try await cache.line(for: document, number: 1, in: repository)
        XCTAssertNil(uncommitted)
        try await repository.stageAll()
        try await repository.commit(message: "Changed")
        let committed = try await cache.line(for: document, number: 1, in: repository)
        XCTAssertEqual(committed?.summary, "Changed")
        XCTAssertNotEqual(committed?.commitHash, original?.commitHash)
        let lastTrace = try String(contentsOf: trace, encoding: .utf8)
        XCTAssertEqual(lastTrace.split(separator: "\n").filter { $0.contains("blame --line-porcelain") }.count, 3)
    }
}
