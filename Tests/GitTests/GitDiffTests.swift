import Foundation
import XCTest
@testable import LiteEditGit

final class GitDiffTests: XCTestCase {
    func testParsesLineNumbersAndPairsChangesWithUTF16Spans() throws {
        let diff = """
        diff --git a/file.txt b/file.txt
        --- a/file.txt
        +++ b/file.txt
        @@ -8,4 +16,5 @@ declaration
         keep
        -开🐱关 mode = 1
        -remove
        +开🐶关 mode = 2
        +replace
        +insert
         tail
        """
        let file = try XCTUnwrap(GitDiff.parse(diff).first)
        let hunk = try XCTUnwrap(file.hunks.first)
        XCTAssertEqual(file.oldPath, "file.txt")
        XCTAssertEqual(file.newPath, "file.txt")
        XCTAssertEqual(hunk.heading, "declaration")
        XCTAssertEqual(hunk.lines.map(\.oldLineNumber), [8, 9, 10, nil, nil, nil, 11])
        XCTAssertEqual(hunk.lines.map(\.newLineNumber), [16, nil, nil, 17, 18, 19, 20])
        let rows = hunk.sideBySideRows
        XCTAssertEqual(rows.map { $0.left?.text }, ["keep", "开🐱关 mode = 1", "remove", nil, "tail"])
        XCTAssertEqual(rows.map { $0.right?.text }, ["keep", "开🐶关 mode = 2", "replace", "insert", "tail"])
        XCTAssertEqual(rows[0].left?.kind, .context)
        XCTAssertEqual(rows[1].left?.lineNumber, 9)
        XCTAssertEqual(rows[1].right?.lineNumber, 17)
        XCTAssertEqual(rows[1].left?.changedSpans, [("开🐱关 mode = 1" as NSString).range(of: "🐱"), ("开🐱关 mode = 1" as NSString).range(of: "1")])
        XCTAssertEqual(rows[1].right?.changedSpans, [("开🐶关 mode = 2" as NSString).range(of: "🐶"), ("开🐶关 mode = 2" as NSString).range(of: "2")])
    }

    func testPatchRetainsContextAroundAndBetweenChanges() throws {
        let diff = """
        diff --git a/sample b/sample
        --- a/sample
        +++ b/sample
        @@ -10,5 +10,5 @@
         first
        -left
        +LEFT
         inside
        -right
        +RIGHT
         last
        """
        let file = try XCTUnwrap(GitDiff.parse(diff).first)
        XCTAssertEqual(try file.patch(forHunkAt: 0), diff + "\n")
    }

    func testLongChangesKeepCommonEdgesAndGraphemeBoundaries() throws {
        let old = "同" + String(repeating: "漢", count: 300) + "👩🏽‍💻"
        let new = "同" + String(repeating: "字", count: 300) + "👩🏽‍💻"
        let input = "diff --git a/test b/test\n@@ -1 +1 @@\n-\(old)\n+\(new)\n"
        let row = try XCTUnwrap(GitDiff.parse(input).first?.hunks.first?.sideBySideRows.first)
        XCTAssertEqual(row.left?.changedSpans, [NSRange(location: 1, length: 300)])
        XCTAssertEqual(row.right?.changedSpans, [NSRange(location: 1, length: 300)])
    }

    func testSelectedHunksUseCurrentIndexCoordinatesAndExactLineEndings() throws {
        let repo = try DiffTestRepository()
        let path = "目录 \"diff\"\tname.txt"
        let original = (1...19).map { "line \($0)" }
        var modified = original
        modified.insert("added early", at: 2)
        modified[modified.count - 1] = "changed last"
        let bytes: ([String]) -> Data = { Data($0.joined(separator: "\r\n").utf8) }
        try repo.write(bytes(original), to: path)
        try repo.git(["add", "--", path])
        try repo.git(["commit", "-m", "baseline"])
        try repo.write(bytes(modified), to: path)

        let unstaged = try repo.diff(path)
        XCTAssertEqual(unstaged.oldPath, path)
        XCTAssertEqual(unstaged.hunks.count, 2)
        let last = try XCTUnwrap(unstaged.hunks.last)
        XCTAssertEqual(last.lines.map(\.kind).suffix(4), [.deletion, .noNewline, .addition, .noNewline])
        XCTAssertEqual(last.sideBySideRows.last?.left?.kind, .noNewline)
        XCTAssertEqual(last.sideBySideRows.last?.right?.kind, .noNewline)
        XCTAssertEqual(last.lines.first?.text, "line 16")
        try repo.apply(unstaged.patchData(forHunkAt: 1))
        var lastOnly = original
        lastOnly[lastOnly.count - 1] = "changed last"
        XCTAssertEqual(try repo.indexContents(path), bytes(lastOnly))

        let remainingWorktreeDiff = try repo.diff(path)
        try repo.apply(remainingWorktreeDiff.patchData(forHunkAt: 0))
        XCTAssertEqual(try repo.indexContents(path), bytes(modified))
        let staged = try repo.diff(path, staged: true)
        try repo.apply(staged.patchData(forHunkAt: 1, staged: true), reverse: true)
        var firstOnly = original
        firstOnly.insert("added early", at: 2)
        XCTAssertEqual(try repo.indexContents(path), bytes(firstOnly))
        XCTAssertEqual(try Data(contentsOf: repo.url.appendingPathComponent(path)), bytes(modified))
    }

    func testPartialHunksStageAndUnstageAdditionsAndDeletions() throws {
        let repo = try DiffTestRepository()
        let path = "starts with space.txt"
        let original = Data((1...20).map { "line \($0)\n" }.joined().utf8)
        try repo.write(original, to: path)
        try repo.git(["add", "--", path])
        try repo.git(["commit", "-m", "baseline"])
        let modified = Data(("first\n" + (1...19).map { "line \($0)\n" }.joined()).utf8)
        try repo.write(modified, to: path)
        let worktreeDiff = try repo.diff(path)
        try repo.apply(worktreeDiff.patchData(forHunkAt: 1))
        let lastRemoved = Data((1...19).map { "line \($0)\n" }.joined().utf8)
        XCTAssertEqual(try repo.indexContents(path), lastRemoved)
        try repo.apply(repo.diff(path).patchData(forHunkAt: 0))
        XCTAssertEqual(try repo.indexContents(path), modified)

        try repo.apply(repo.diff(path, staged: true).patchData(forHunkAt: 1, staged: true), reverse: true)
        XCTAssertEqual(try repo.indexContents(path), Data("first\n".utf8) + original)
        try repo.apply(repo.diff(path, staged: true).patchData(forHunkAt: 0, staged: true), reverse: true)
        XCTAssertEqual(try repo.indexContents(path), original)
    }

    func testUntrackedAndDeletedFilesPreserveFileMetadata() throws {
        let repo = try DiffTestRepository()
        let path = "example script.sh"
        let contents = Data("#!/bin/sh\nprintf hi".utf8)
        try repo.write(contents, to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.url.appendingPathComponent(path).path)
        let untracked = try XCTUnwrap(GitDiff.parse(repo.git(["diff", "--no-index", "--", "/dev/null", path], ok: [1])).first)
        XCTAssertNil(untracked.oldPath)
        XCTAssertEqual(untracked.newPath, path)
        try repo.apply(untracked.patchData(forHunkAt: 0))
        XCTAssertEqual(try repo.indexContents(path), contents)
        XCTAssertTrue(String(decoding: try repo.git(["ls-files", "--stage"]), as: UTF8.self).hasPrefix("100755 "))
        try repo.git(["commit", "-m", "baseline"])
        try FileManager.default.removeItem(at: repo.url.appendingPathComponent(path))
        let worktree = try repo.diff(path)
        XCTAssertNil(worktree.newPath)
        try repo.apply(worktree.patchData(forHunkAt: 0))
        XCTAssertEqual(try repo.git(["ls-files"]), Data())
        try repo.apply(repo.diff(path, staged: true).patchData(forHunkAt: 0, staged: true), reverse: true)
        XCTAssertEqual(try repo.indexContents(path), contents)
        XCTAssertTrue(String(decoding: try repo.git(["ls-files", "--stage"]), as: UTF8.self).hasPrefix("100755 "))
    }

    func testUnstagingRenamedFileHunkKeepsRenameAndRawContent() throws {
        let repo = try DiffTestRepository()
        let oldPath = "old path.txt"
        let newPath = "new\npath.txt"
        let unchanged = Data((1...12).map { "unchanged line \($0)\n" }.joined().utf8)
        let original = unchanged + Data([0xE9, 0x0A])
        let modified = unchanged + Data([0xEB, 0x0A])
        try repo.write(original, to: oldPath)
        try repo.git(["add", "--", oldPath])
        try repo.git(["commit", "-m", "baseline"])
        try repo.git(["mv", "--", oldPath, newPath])
        try repo.write(modified, to: newPath)
        try repo.git(["add", "--", newPath])
        let raw = try repo.git(["diff", "--cached", "--find-renames", "--"])
        let file = try XCTUnwrap(GitDiff.parse(raw).first)
        XCTAssertEqual(file.oldPath, oldPath)
        XCTAssertEqual(file.newPath, newPath)
        let hunk = try XCTUnwrap(file.hunks.first)
        try repo.apply(hunk.patchData(forFilePath: newPath, staged: true), reverse: true)
        XCTAssertEqual(try repo.indexContents(newPath), original)
        XCTAssertEqual(try repo.git(["ls-files", "-z"]), Data(newPath.utf8) + Data([0]))
        XCTAssertEqual(try Data(contentsOf: repo.url.appendingPathComponent(newPath)), modified)
    }
}

private final class DiffTestRepository {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git(["init", "-q"])
        try git(["config", "user.name", "Diff Test"])
        try git(["config", "user.email", "diff@example.com"])
        try git(["config", "core.autocrlf", "false"])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ data: Data, to path: String) throws {
        try data.write(to: url.appendingPathComponent(path))
    }

    func indexContents(_ path: String) throws -> Data {
        try git(["show", ":\(path)"])
    }

    func diff(_ path: String, staged: Bool = false) throws -> GitFileDiff {
        var arguments = ["diff", "--no-ext-diff", "--no-color", "--unified=3"]
        if staged { arguments.append("--cached") }
        arguments += ["--", path]
        return try XCTUnwrap(GitDiff.parse(git(arguments)).first)
    }

    func apply(_ patch: Data, reverse: Bool = false) throws {
        let patchURL = url.appendingPathComponent(".git/test.patch")
        try patch.write(to: patchURL)
        let arguments = ["apply", "--cached", "--unidiff-zero", "--whitespace=nowarn"]
        try git(arguments + (reverse ? ["-R"] : []) + [patchURL.path])
    }

    @discardableResult
    func git(_ arguments: [String], ok: [Int32] = [0]) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = url
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard ok.contains(process.terminationStatus) else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: result, as: UTF8.self)
            ])
        }
        return result
    }
}
