import Foundation
import LiteEditGit
import XCTest

final class GitCommandRunnerTests: XCTestCase {
    func testDrainsBothPipesWhileSendingInput() async throws {
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/bin/sh"))
        let input = Data(repeating: 0x61, count: 256 * 1024)
        let result = try await runner.run(
            ["-c", "dd if=/dev/zero bs=65536 count=4 3>&2 2>/dev/null 1>&3; cat"],
            cwd: FileManager.default.temporaryDirectory,
            input: input
        )
        XCTAssertEqual(result.stdout, input)
        XCTAssertEqual(result.stderr, Data(repeating: 0, count: input.count))
    }

    func testReturnsCommandFailureWhenChildClosesInputEarly() async throws {
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/bin/sh"))
        do {
            _ = try await runner.run(
                ["-c", "exec 0<&-; printf 'bad input\\n' >&2; exit 7"],
                cwd: FileManager.default.temporaryDirectory,
                input: Data(repeating: 0x61, count: 256 * 1024)
            )
            XCTFail("Expected command failure")
        } catch GitError.commandFailed(_, let status, let stderr) {
            XCTAssertEqual(status, 7)
            XCTAssertEqual(stderr, "bad input")
        }
    }

    func testCancellationTerminatesRunningCommand() async throws {
        let runner = GitCommandRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"))
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await runner.run(["10"], cwd: FileManager.default.temporaryDirectory) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch GitError.cancelled {
            XCTAssertLessThan(clock.now - start, .seconds(3))
        }
    }
}
