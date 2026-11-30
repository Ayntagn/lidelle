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

    func testWorktreeMarkersUseTheIndexForStagedRenamesAndLiteralPaths() async throws {
        try await withRepository { fixture in
            let path = "new [draft].txt"
            try fixture.write("one\r\ntwo\r\n", to: "old.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Initial")
            try await fixture.git(["mv", "--", "old.txt", path])
            try fixture.write("one\r\nchanged\r\n", to: path)
            let changes = try await fixture.repository.worktreeDiff(for: path, context: 0)
            XCTAssertEqual(changes.map(\.newPath), [path])
            XCTAssertEqual(changes.flatMap(\.lineChanges), [.init(line: 2, endLine: 2, kind: .modified)])
            try await fixture.repository.stageFile(path)
            let clean = try await fixture.repository.worktreeDiff(for: path)
            XCTAssertTrue(clean.isEmpty)
            let untracked = "untracked [file].txt"
            try fixture.write("a\nb\n", to: untracked)
            let added = try await fixture.repository.worktreeDiff(for: untracked)
            XCTAssertEqual(added.flatMap(\.lineChanges), [.init(line: 1, endLine: 2, kind: .added)])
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

    func testBranchPickerListsRecentCheckoutsAndUsefulRemoteBranches() async throws {
        try await withRepository { fixture in
            try fixture.write("baseline\n", to: "seed.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try await fixture.repository.createBranch(name: "unused", checkout: false)
            try await fixture.repository.createBranch(name: "release")
            try await fixture.repository.createBranch(name: "feature/branch")
            try await fixture.repository.checkout(branch: "main")
            try await fixture.git(["config", "remote.origin.url", "example.invalid"])
            try await fixture.git(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"])
            try await fixture.git(["update-ref", "refs/remotes/origin/review/topic", "HEAD"])
            try await fixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/review/topic"])

            let branches = try await fixture.repository.branchesForCheckout()
            XCTAssertEqual(branches.map(\.name), ["main", "feature/branch", "release", "unused", "origin/review/topic"])
            XCTAssertEqual(branches.filter(\.isCurrent).map(\.name), ["main"])
            let remote = try XCTUnwrap(branches.last)
            XCTAssertTrue(remote.isRemote)
            try await fixture.repository.checkout(remote)
            let status = try await fixture.repository.status()
            XCTAssertEqual(status.branch.head, "review/topic")
            XCTAssertEqual(status.branch.upstream, "origin/review/topic")
            let refreshed = try await fixture.repository.branchesForCheckout()
            XCTAssertFalse(refreshed.contains { $0.name == "origin/review/topic" })
        }
    }

    func testStashLifecycleIncludesUntrackedFilesAndPreservesMessage() async throws {
        try await withRepository { fixture in
            let tracked = "tracked [draft].txt"
            let untracked = "untracked 改动.txt"
            try fixture.write("before\n", to: tracked)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            let initiallyEmpty = try await fixture.repository.listStashes()
            XCTAssertTrue(initiallyEmpty.isEmpty)

            try fixture.write("after\n", to: tracked)
            try fixture.write("new\n", to: untracked)
            let message = "Work in progress 🙂\n\nA second paragraph"
            try await fixture.repository.createStash(message: message, includeUntracked: true)
            let entries = try await fixture.repository.listStashes()
            XCTAssertEqual(entries.count, 1)
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(entry.ref, "stash@{0}")
            XCTAssertEqual(entry.branch, "main")
            XCTAssertEqual(entry.message, message)
            XCTAssertFalse(entry.oid.isEmpty)
            XCTAssertLessThan(abs(entry.date.timeIntervalSinceNow), 60)

            let clean = try await fixture.repository.status()
            XCTAssertTrue(clean.entries.isEmpty)
            // Repositories can customize diff prefixes. The parser still needs Git's standard paths.
            try await fixture.git(["config", "diff.noprefix", "true"])
            let diff = try await fixture.repository.stashDiff(ref: entry.ref)
            XCTAssertEqual(Set(diff.compactMap(\.newPath)), [tracked, untracked])
            XCTAssertTrue(diff.flatMap(\.hunks).flatMap(\.lines).contains { $0.text == "new" })

            try await fixture.repository.applyStash(ref: entry.oid)
            let applied = try await fixture.repository.listStashes()
            XCTAssertEqual(applied, entries)
            XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent(untracked), encoding: .utf8), "new\n")
            try await fixture.git(["restore", "--", tracked])
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent(untracked))

            try await fixture.repository.popStash(ref: entry.ref)
            let popped = try await fixture.repository.listStashes()
            XCTAssertTrue(popped.isEmpty)
            XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent(tracked), encoding: .utf8), "after\n")
            XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent(untracked), encoding: .utf8), "new\n")
            try await fixture.repository.createStash(message: nil, includeUntracked: false)
            let trackedOnly = try await fixture.repository.listStashes()
            let newest = try XCTUnwrap(trackedOnly.first)
            let trackedDiffs = try await fixture.repository.stashDiff(ref: newest.ref)
            XCTAssertEqual(trackedDiffs.compactMap(\.newPath), [tracked])
            try await fixture.repository.dropStash(ref: newest.ref)
            let dropped = try await fixture.repository.listStashes()
            XCTAssertTrue(dropped.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(untracked).path))
        }
    }

    func testDropRejectsAReusedStashIndex() async throws {
        try await withRepository { fixture in
            try fixture.write("baseline\n", to: "seed.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try fixture.write("first change\n", to: "seed.txt")
            try await fixture.repository.createStash(message: "First", includeUntracked: false)
            let stashes = try await fixture.repository.listStashes()
            let first = try XCTUnwrap(stashes.first)
            try fixture.write("second change\n", to: "seed.txt")
            try await fixture.repository.createStash(message: "Second", includeUntracked: false)
            do {
                try await fixture.repository.dropStash(ref: first.ref, expectedOID: first.oid)
                XCTFail("Dropping a stale index should fail.")
            } catch GitError.malformedOutput {
                let remaining = try await fixture.repository.listStashes()
                XCTAssertEqual(remaining.map(\.message), ["Second", "First"])
            }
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

    func testStagesAndUnstagesSelectedLinesInOneHunk() async throws {
        try await withRepository { fixture in
            let path = "example.txt"
            let original = "start\nold-a\nold-b\nkeep\nold-c\nend\n"
            let modified = "start\nnew-a\nnew-b\nkeep\nnew-c\nend\n"
            try fixture.write(original, to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try fixture.write(modified, to: path)
            let changes = try await fixture.repository.diff(staged: false)
            let hunk = try XCTUnwrap(changes.first?.hunks.first)
            XCTAssertEqual(changes.first?.hunks.count, 1)

            try await fixture.repository.stageLines([1, 4, 6, 7], in: hunk, filePath: path)
            let staged = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(staged.stdout, Data("start\nold-b\nnew-b\nkeep\nnew-c\nend\n".utf8))
            let stagedChanges = try await fixture.repository.diff(staged: true)
            let stagedHunk = try XCTUnwrap(stagedChanges.first?.hunks.first)
            let indices = IndexSet(stagedHunk.lines.indices.filter {
                ["old-a", "new-b"].contains(stagedHunk.lines[$0].text)
            })
            try await fixture.repository.unstageLines(indices, in: stagedHunk, filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data("start\nold-a\nold-b\nkeep\nnew-c\nend\n".utf8))
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)), Data(modified.utf8))
        }
    }

    func testSelectedLinesPreserveCRLFAndMissingFinalNewline() async throws {
        try await withRepository { fixture in
            let path = "改动 🙂.txt"
            let original = "one\r\nold\r\nkeep\r\nlast"
            let modified = "one\r\nnew\r\nkeep\r\n尾巴🙂"
            try fixture.write(original, to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try fixture.write(modified, to: path)
            let changes = try await fixture.repository.diff(staged: false)
            let hunk = try XCTUnwrap(changes.first?.hunks.first)

            try await fixture.repository.stageLines([1, 2, 4, 6], in: hunk, filePath: path)
            let changesInIndex = try await fixture.repository.diff(staged: true)
            let staged = try XCTUnwrap(changesInIndex.first?.hunks.first)
            try await fixture.repository.unstageLines([1, 2], in: staged, filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data("one\r\nold\r\nkeep\r\n尾巴🙂".utf8))
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)), Data(modified.utf8))
        }
    }

    func testStagesNewFilePartiallyAndKeepsItsRemainingStagedLines() async throws {
        try await withRepository { fixture in
            let path = "new.txt"
            try fixture.write("one\ntwo\nthree", to: path)
            let entry = try await fixture.repository.status().entries.first
            let changes = try await fixture.repository.diff(for: XCTUnwrap(entry), staged: false)
            try await fixture.repository.stageLines([0, 2], in: XCTUnwrap(changes.first?.hunks.first), filePath: path)
            let staged = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(staged.stdout, Data("one\nthree".utf8))
            let stagedChanges = try await fixture.repository.diff(staged: true)
            try await fixture.repository.unstageLines([0], in: XCTUnwrap(stagedChanges.first?.hunks.first), filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data("three".utf8))
        }
    }

    func testSelectedInsertionAfterAnUnterminatedLineKeepsTheExistingText() async throws {
        try await withRepository { fixture in
            let path = "example.txt"
            let original = "one\r\nlast"
            let modified = "one\r\nlast\r\nselected\r\nunstaged"
            try fixture.write(original, to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            try fixture.write(modified, to: path)
            let changes = try await fixture.repository.diff(staged: false)
            let hunk = try XCTUnwrap(changes.first?.hunks.first)
            let index = try XCTUnwrap(hunk.lines.firstIndex { $0.text == "selected" })

            try await fixture.repository.stageLines(IndexSet(integer: index), in: hunk, filePath: path)
            let staged = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(staged.stdout, Data("one\r\nlast\r\nselected\r\n".utf8))
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)), Data(modified.utf8))
        }
    }

    func testPartialDeletionPreservesIndexPathAndUnstagingCanRestoreIt() async throws {
        try await withRepository { fixture in
            let path = "removed.txt"
            try fixture.write("one\ntwo\nthree", to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Baseline")
            let file = fixture.root.appendingPathComponent(path)
            try FileManager.default.removeItem(at: file)
            let changes = try await fixture.repository.diff(staged: false)
            let hunk = try XCTUnwrap(changes.first?.hunks.first)

            try await fixture.repository.stageLines([1], in: hunk, filePath: path)
            let partial = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(partial.stdout, Data("one\nthree".utf8))

            try await fixture.repository.stageFile(path)
            let staged = try await fixture.repository.diff(staged: true)
            let stagedHunk = try XCTUnwrap(staged.first?.hunks.first)
            try await fixture.repository.unstageLines([1], in: stagedHunk, filePath: path)
            let index = try await fixture.git(["show", ":\(path)"])
            XCTAssertEqual(index.stdout, Data("two\n".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testHistoryGraphAndCommitDiffInBranchedRepository() async throws {
        try await withRepository { fixture in
            try fixture.write("root\n", to: "root.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Root")
            try await fixture.repository.createBranch(name: "topic")
            try fixture.write("topic work\n", to: "topic.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Topic")
            try await fixture.git(["tag", "v1"])
            try await fixture.repository.checkout(branch: "main")
            try fixture.write("main work\n", to: "main.txt")
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "Main")
            try await fixture.git(["merge", "--no-ff", "-m", "合并 🙂", "topic"])

            let history = try await fixture.repository.history(maxCount: 10)
            let merge = try XCTUnwrap(history.first)
            XCTAssertEqual(history.count, 4)
            XCTAssertEqual(merge.subject, "合并 🙂")
            XCTAssertEqual(merge.author, "LiteEdit Test")
            XCTAssertEqual(merge.refs, ["HEAD -> main"])
            let bySubject = Dictionary(uniqueKeysWithValues: history.map { ($0.subject, $0) })
            let main = try XCTUnwrap(bySubject["Main"])
            let topic = try XCTUnwrap(bySubject["Topic"])
            let root = try XCTUnwrap(bySubject["Root"])
            XCTAssertEqual(merge.parentHashes, [main.hash, topic.hash])
            XCTAssertEqual(Set(topic.refs), ["tag: v1", "topic"])

            let graph = GitCommitGraphLayout(commits: history)
            XCTAssertEqual(graph, GitCommitGraphLayout(commits: history))
            let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.commit.hash, $0) })
            XCTAssertEqual(nodes[main.hash]?.lane, nodes[merge.hash]?.lane)
            XCTAssertNotEqual(nodes[main.hash]?.lane, nodes[topic.hash]?.lane)
            XCTAssertNotEqual(nodes[main.hash]?.colorIndex, nodes[topic.hash]?.colorIndex)
            XCTAssertTrue(try XCTUnwrap(nodes[root.hash]).outgoing.isEmpty)
            XCTAssertEqual(Set(graph.edges.map { [$0.childHash, $0.parentHash] }), [
                [merge.hash, main.hash], [merge.hash, topic.hash], [main.hash, root.hash], [topic.hash, root.hash],
            ])
            let mergedDiff = try await fixture.repository.commitDiff(hash: merge.hash)
            XCTAssertEqual(mergedDiff.first?.newPath, "topic.txt")
            XCTAssertEqual(mergedDiff.first?.hunks.first?.lines.first?.text, "topic work")
            let short = try await fixture.repository.history(maxCount: 1)
            XCTAssertEqual(short, [merge])
        }
    }

    func testBlameAttributesCommittedAndWorkingTreeLinesWithUnicode() async throws {
        try await withRepository { fixture in
            let path = "文件.txt"
            try await fixture.git(["config", "user.name", "程小明"])
            try fixture.write("first\nsecond\nthird\n", to: path)
            try await fixture.repository.stageAll()
            try await fixture.repository.commit(message: "提交 🙂")
            try fixture.write("first\n修改 🙂\nthird\n", to: path)

            let lines = try await fixture.repository.blame(path: path)
            XCTAssertEqual(lines.map(\.lineNumber), [1, 2, 3])
            XCTAssertEqual(lines.map(\.isUncommitted), [false, true, false])
            XCTAssertEqual(lines[0].author, "程小明")
            XCTAssertEqual(lines[0].summary, "提交 🙂")
            XCTAssertEqual(lines[0].shortHash, String(lines[0].commitHash.prefix(8)))
            XCTAssertNotNil(lines[0].timestamp)
            XCTAssertEqual(lines[1].shortHash, "00000000")
            XCTAssertNil(lines[1].timestamp)
            let unsaved = try await fixture.repository.blame(path: path, contents: "first\nsecond\n第三\n")
            XCTAssertEqual(unsaved.map(\.isUncommitted), [false, false, true])
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(path)),
                           Data("first\n修改 🙂\nthird\n".utf8))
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
        _ = try await runner.run(["config", "core.autocrlf", "false"], cwd: root)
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
