import Foundation
import LiteEditGit
import XCTest

final class GitRepositoryTests: XCTestCase {
    func testDiscoversNestedRepositoryAndLinkedWorktree() async throws {
        try await withRepository { fixture in
            let nested = fixture.root.appendingPathComponent("sub directory")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let nestedRepository = try await GitRepository.discover(at: nested)
            XCTAssertEqual(nestedRepository?.root.path, fixture.root.path)
            XCTAssertEqual(nestedRepository?.gitDirectory.path, fixture.root.appendingPathComponent(".git").path)
            XCTAssertEqual(nestedRepository?.commonDirectory, nestedRepository?.gitDirectory)
            try fixture.write("content\n", to: "seed.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            let linked = fixture.container.appendingPathComponent("linked worktree")
            try await fixture.git(["worktree", "add", "-b", "linked", linked.path])
            let linkedRepository = try await GitRepository.discover(at: linked)
            XCTAssertEqual(linkedRepository?.root.path, linked.path)
            XCTAssertEqual(linkedRepository?.commonDirectory, nestedRepository?.gitDirectory)
            XCTAssertEqual(linkedRepository?.gitDirectory.lastPathComponent, "linked-worktree")
            let outsideRepository = try await GitRepository.discover(at: fixture.container)
            XCTAssertNil(outsideRepository)
        }
    }

    func testParsesOrdinaryRenamedUntrackedAndIgnoredPaths() async throws {
        try await withRepository { fixture in
            try fixture.write("*.ignored\n", to: ".gitignore")
            try fixture.write("rename\n", to: "old name\t.txt")
            try fixture.write("old\n", to: "edited.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            try await fixture.git(["mv", "--", "old name\t.txt", "new name\n.txt"])
            try fixture.write("staged\n", to: "edited.txt")
            try await fixture.repository.stageFile("edited.txt")
            try fixture.write("worktree\n", to: "edited.txt")
            try fixture.write("new\n", to: " leading.txt")
            try fixture.write("combining\n", to: "\u{0301}leading.txt")
            try fixture.write("ignored\n", to: "secret.ignored")

            let status = try await fixture.repository.status(includeIgnored: true)
            let byPath = Dictionary(uniqueKeysWithValues: status.entries.map { ($0.path, $0) })
            XCTAssertEqual(status.branch.head, "main")
            XCTAssertEqual(byPath["edited.txt"]?.kind, .ordinary)
            XCTAssertEqual(byPath["edited.txt"]?.indexStatus, "M")
            XCTAssertEqual(byPath["edited.txt"]?.worktreeStatus, "M")
            XCTAssertEqual(byPath["new name\n.txt"]?.kind, .renamedOrCopied)
            XCTAssertEqual(byPath["new name\n.txt"]?.originalPath, "old name\t.txt")
            XCTAssertEqual(byPath["new name\n.txt"]?.indexStatus, "R")
            XCTAssertEqual(byPath[" leading.txt"]?.kind, .untracked)
            XCTAssertEqual(byPath["\u{0301}leading.txt"]?.kind, .untracked)
            XCTAssertEqual(byPath["secret.ignored"]?.kind, .ignored)
            let ordinaryStatus = try await fixture.repository.status()
            XCTAssertFalse(ordinaryStatus.entries.contains { $0.kind == .ignored })
        }
    }

    func testBranchTrackingAndConflictStatus() async throws {
        try await withRepository { fixture in
            try fixture.write("base\n", to: "conflict.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            try await fixture.repository.createBranch(name: "other", checkout: false)
            try await fixture.git(["branch", "--set-upstream-to=other", "main"])
            try fixture.write("main\n", to: "conflict.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Main")
            try await fixture.repository.checkout(branch: "other")
            try fixture.write("other\n", to: "conflict.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Other")
            try await fixture.repository.checkout(branch: "main")
            let status = try await fixture.repository.status()
            XCTAssertEqual(status.branch.upstream, "other")
            XCTAssertEqual(status.branch.ahead, 1)
            XCTAssertEqual(status.branch.behind, 1)

            let merge = try await fixture.git(["merge", "other"], accepting: [1])
            XCTAssertEqual(merge.exitStatus, 1)
            let entry = try await fixture.repository.status().entries.first
            XCTAssertEqual(entry?.kind, .unmerged)
            XCTAssertEqual(entry?.indexStatus, "U")
            XCTAssertEqual(entry?.worktreeStatus, "U")
            let diff = try await fixture.repository.diff(for: XCTUnwrap(entry), staged: false)
            XCTAssertEqual(diff.first?.newPath, "conflict.txt")
            XCTAssertEqual(diff.first?.hunks.count, 1)
        }
    }

    func testStagesAndUnstagesWithoutCreatingACommitOnAnUnbornBranch() async throws {
        try await withRepository { fixture in
            try fixture.write("literal\n", to: ":(glob)*.txt")
            try fixture.write("other\n", to: "other.txt")
            let before = try await fixture.repository.status()
            XCTAssertTrue(before.branch.isUnborn)
            try await fixture.repository.stageFile(":(glob)*.txt")
            let staged = try await fixture.repository.status()
            XCTAssertEqual(staged.entries.filter(\.isStaged).map(\.path), [":(glob)*.txt"])
            try fixture.write("modified after staging\n", to: ":(glob)*.txt")
            try await fixture.repository.unstageFile(":(glob)*.txt")
            let unstaged = try await fixture.repository.status()
            XCTAssertEqual(unstaged.entries.filter(\.isUnstaged).count, 2)
            try await fixture.repository.stageAll()
            try await fixture.repository.unstageAll()
            let after = try await fixture.repository.status()
            XCTAssertEqual(after.entries.map(\.kind), [.untracked, .untracked])
            XCTAssertTrue(after.branch.isUnborn)
            XCTAssertEqual(
                try String(contentsOf: fixture.root.appendingPathComponent(":(glob)*.txt")),
                "modified after staging\n"
            )
        }
    }

    func testUnstagesRenameAndCommitsMultilineMessage() async throws {
        try await withRepository { fixture in
            try fixture.write("file\n", to: "old.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Subject\n\nBody paragraph\n")
            let log = try await fixture.git(["log", "-1", "--format=%B"])
            XCTAssertEqual(String(decoding: log.stdout, as: UTF8.self), "Subject\n\nBody paragraph\n\n")
            try await fixture.git(["mv", "--", "old.txt", "new.txt"])
            let renamed = try await fixture.repository.status().entries.first
            try await fixture.repository.unstage(XCTUnwrap(renamed))
            let unstaged = try await fixture.repository.status()
            XCTAssertEqual(unstaged.entries.filter(\.isStaged).count, 0)
            XCTAssertEqual(Set(unstaged.entries.map(\.path)), ["old.txt", "new.txt"])
            try await fixture.repository.stageAll()
            try await fixture.repository.unstageAll()
            let allUnstaged = try await fixture.repository.status()
            XCTAssertEqual(allUnstaged.entries.filter(\.isStaged).count, 0)
            try await fixture.repository.createBranch(name: "topic")
            let branches = try await fixture.repository.branches()
            XCTAssertEqual(branches.map(\.name), ["main", "topic"])
            XCTAssertEqual(branches.filter(\.isCurrent).map(\.name), ["topic"])
            try await fixture.git(["switch", "--detach", "HEAD"])
            let detached = try await fixture.repository.status()
            XCTAssertTrue(detached.branch.isDetached)
            XCTAssertNotNil(detached.branch.oid)
        }
    }

    func testBulkAndUntrackedDiffsLeaveTheIndexUnchanged() async throws {
        try await withRepository { fixture in
            try fixture.write("old\n", to: "first.txt")
            try fixture.write("old\n", to: "second.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            try fixture.write("new\n", to: "first.txt")
            try fixture.write("new\n", to: "second.txt")
            try fixture.write("new\n", to: "untracked name.txt")
            try await fixture.repository.stageFile("first.txt")

            let staged = try await fixture.repository.diff(staged: true)
            XCTAssertEqual(staged.map(\.newPath), ["first.txt"])
            let unstaged = try await fixture.repository.diff(staged: false)
            XCTAssertEqual(unstaged.map(\.newPath), ["second.txt"])
            let untracked = try await fixture.repository.status().entries.first { $0.kind == .untracked }
            let preview = try await fixture.repository.untrackedDiff(for: XCTUnwrap(untracked))
            XCTAssertNil(preview.first?.oldPath)
            XCTAssertEqual(preview.first?.newPath, "untracked name.txt")
            XCTAssertEqual(preview.first?.hunks.count, 1)
            let unchanged = try await fixture.repository.status()
            XCTAssertEqual(unchanged.entries.first { $0.path == "untracked name.txt" }?.kind, .untracked)
        }
    }

    func testHunkOperationsChangeOnlyTheIndex() async throws {
        try await withRepository { fixture in
            let path = "file with spaces.txt"
            let original = (1...20).map { "original \($0)\n" }
            var modified = original
            modified[0] = "first edit\n"
            modified[19] = "second edit\n"
            try fixture.write(original.joined(), to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            try fixture.write(modified.joined(), to: path)

            let diffs = try await fixture.repository.diff(staged: false)
            let hunks = try XCTUnwrap(diffs.first).hunks
            XCTAssertEqual(hunks.count, 2)
            try await fixture.repository.stageHunk(XCTUnwrap(hunks.last), filePath: path)
            var expected = original
            expected[19] = "second edit\n"
            let stagedContents = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(stagedContents.stdout, Data(expected.joined().utf8))

            let staged = try await fixture.repository.diff(staged: true)
            let stagedHunk = try XCTUnwrap(staged.first?.hunks.first)
            try await fixture.repository.unstageHunk(stagedHunk, filePath: path)
            let unstagedContents = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(unstagedContents.stdout, Data(original.joined().utf8))
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)), Data(modified.joined().utf8))
        }
    }

    func testStagesNewFileFromUntrackedHunkAndUnstagesOnUnbornBranch() async throws {
        try await withRepository { fixture in
            let path = "未跟踪 🙂.txt"
            let text = "first\r\nlast"
            try fixture.write(text, to: path)
            let entry = try await fixture.repository.status().entries.first
            let preview = try await fixture.repository.diff(for: XCTUnwrap(entry), staged: false)
            try await fixture.repository.stageHunk(XCTUnwrap(preview.first?.hunks.first), filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data(text.utf8))

            let staged = try await fixture.repository.diff(staged: true)
            try await fixture.repository.unstageHunk(XCTUnwrap(staged.first?.hunks.first), filePath: path)
            let after = try await fixture.repository.status()
            XCTAssertEqual(after.entries.map(\.kind), [.untracked])
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)), Data(text.utf8))
        }
    }

    func testStaleInsertionCannotApplyAtTheWrongIndexLocation() async throws {
        try await withRepository { fixture in
            let path = "example.txt"
            try fixture.write("first\nsecond\nthird\nfourth\n", to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try fixture.write("first\nsecond\ninserted\nthird\nfourth\n", to: path)
            let diffs = try await fixture.repository.diff(staged: false)
            let hunk = try XCTUnwrap(diffs.first?.hunks.first)

            try fixture.write("external\nfirst\nsecond\nthird\nfourth\n", to: path)
            try await fixture.repository.stageFile(path)
            try await fixture.repository.stageHunk(hunk, filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data("external\nfirst\nsecond\ninserted\nthird\nfourth\n".utf8))
        }
    }

    private func withRepository(_ test: (GitFixture) async throws -> Void) async throws {
        let container = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LiteEditGitTests-\(UUID().uuidString)")
        let root = container.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let runner = GitCommandRunner(environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
        _ = try await runner.run(["init", "-b", "main"], cwd: root)
        _ = try await runner.run(["config", "user.name", "LiteEdit Test"], cwd: root)
        _ = try await runner.run(["config", "user.email", "liteedit@example.com"], cwd: root)
        let found = try await GitRepository.discover(at: root, runner: runner)
        try await test(GitFixture(container: container, root: root, repository: XCTUnwrap(found), runner: runner))
    }
}

private struct GitFixture {
    let container: URL
    let root: URL
    let repository: GitRepository
    let runner: GitCommandRunner

    func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }

    @discardableResult
    func git(_ arguments: [String], accepting: Set<Int32> = [0]) async throws -> GitCommandResult {
        try await runner.run(arguments, cwd: root, acceptedExitStatuses: accepting)
    }
}
