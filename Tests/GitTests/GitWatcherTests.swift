import CoreServices
import Foundation
import LiteEditGit
import XCTest

final class GitWatcherTests: XCTestCase {
    func testWatchesWorktreeAndSharedRefsAndCanStop() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteEditGitWatcherTests-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        let main = container.appendingPathComponent("main")
        let linked = container.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let runner = GitCommandRunner(environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
        _ = try await runner.run(["init", "-b", "main"], cwd: main)
        _ = try await runner.run([
            "-c", "user.name=LiteEdit Test", "-c", "user.email=liteedit@example.com",
            "commit", "--allow-empty", "-m", "Initial"
        ], cwd: main)
        _ = try await runner.run(["worktree", "add", "-b", "linked", linked.path], cwd: main)
        let found = try await GitRepository.discover(at: linked, runner: runner)
        let repository = try XCTUnwrap(found)
        guard fseventsAvailable(at: linked) else {
            throw XCTSkip("The test environment does not allow starting FSEvents streams.")
        }
        let worktreeChange = expectation(description: "Worktree file event")
        let worktreeWatcher = try GitWatcher(repository: repository, debounceInterval: 0.05) {
            worktreeChange.fulfill()
        }
        try Data("edited\n".utf8).write(to: linked.appendingPathComponent("new.txt"))
        await fulfillment(of: [worktreeChange], timeout: 5)
        worktreeWatcher.stop()

        let refChange = expectation(description: "Shared reference event")
        let refWatcher = try GitWatcher(repository: repository, debounceInterval: 0.05) {
            refChange.fulfill()
        }
        _ = try await runner.run(["branch", "elsewhere"], cwd: main)
        await fulfillment(of: [refChange], timeout: 5)
        refWatcher.stop()

        let afterStop = expectation(description: "No callback after stop")
        afterStop.isInverted = true
        let stoppedWatcher = try GitWatcher(repository: repository, debounceInterval: 0.05) {
            afterStop.fulfill()
        }
        stoppedWatcher.stop()
        try Data("edited again\n".utf8).write(to: linked.appendingPathComponent("new.txt"))
        await fulfillment(of: [afterStop], timeout: 0.3)
    }

    private func fseventsAvailable(at directory: URL) -> Bool {
        guard let stream = FSEventStreamCreate(
            nil, { _, _, _, _, _, _ in }, nil, [directory.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, 0
        ) else { return false }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "GitWatcherTests.probe"))
        let started = FSEventStreamStart(stream)
        if started { FSEventStreamStop(stream) }
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        return started
    }
}
