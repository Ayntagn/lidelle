import Foundation
import LiteEditCore
import XCTest

final class ExternalFormatterTests: XCTestCase {
    func testLiteralArgumentsAndUTF8RoundTrip() async throws {
        let file = "/tmp/中文 👩‍💻; $HOME.py"
        let source = "print('中文🙂')\r\n"
        let invocation = ExternalFormatterService.Invocation(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '%s\\n' \"$1\"; exec /bin/cat", "formatter", file])
        let result = try await ExternalFormatterService().run(invocation, input: source)
        XCTAssertEqual(Array(result.utf8), Array((file + "\n" + source).utf8))
    }

    func testDrainsStderrWhileWritingLargeUTF8Stdin() async throws {
        let invocation = ExternalFormatterService.Invocation(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/bin/dd if=/dev/zero bs=1024 count=128 >&2; exec /bin/cat"])
        let input = "\u{FEFF}" + String(repeating: "中文🙂\r\n", count: 24_000)
        let result = try await ExternalFormatterService().run(invocation, input: input)
        XCTAssertTrue(result.utf8.elementsEqual(input.utf8))
    }

    func testCancellationAndInvalidUTF8() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let service = ExternalFormatterService()
        let task = Task {
            try await service.run(.init(executable: shell, arguments: ["-c", "exec /bin/sleep 10"]), input: "")
        }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        do {
            _ = try await service.run(.init(executable: shell, arguments: ["-c", "printf '\\377'"]), input: "")
            XCTFail("Expected invalid UTF-8")
        } catch ExternalFormatterService.Failure.invalidUTF8 {}
    }

    func testTimeoutAndOutputLimit() async throws {
        let executable = URL(fileURLWithPath: "/bin/sh")
        let service = ExternalFormatterService(timeout: 0.15, outputLimit: 256)
        do {
            _ = try await service.run(.init(executable: executable, arguments: ["-c", "exec /bin/sleep 10"]), input: "")
            XCTFail("Expected timeout")
        } catch ExternalFormatterService.Failure.timedOut {}
        do {
            _ = try await service.run(.init(executable: executable, arguments: ["-c", "exec /usr/bin/yes"]), input: "")
            XCTFail("Expected output limit")
        } catch ExternalFormatterService.Failure.outputLimit {}
    }
}
