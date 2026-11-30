import XCTest
@testable import LiteEditCore

final class CLISocketTests: TemporaryDirectoryTestCase {
    func testClientTruncatesAtSixteenMiBWithBoundedFrames() async throws {
        let source = directory.appendingPathComponent("stdin")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: nil))
        let writer = try FileHandle(forWritingTo: source)
        let limit = 16 * 1024 * 1024
        try writer.truncate(atOffset: UInt64(limit + 27))
        try writer.close()
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        let helper = CLISocket(adopting: fds[0])
        let app = CLISocket(adopting: fds[1])
        try helper.setTimeout(seconds: 5)
        try app.setTimeout(seconds: 5)
        let id = UUID()

        let peer = Task.detached {
            defer { app.interrupt() }
            try app.send(.init(kind: .hello, id: id))
            let request = try await app.receiveAsync(for: id)
            guard request.request?.stdin == true else { throw CLIError("Expected a streaming request") }
            try app.send(.init(kind: .accepted, id: id))
            var total = 0
            while true {
                let frame = try await app.receiveAsync(for: id)
                if frame.kind == .eof {
                    try app.send(.init(kind: .finished, id: id))
                    return (total, frame.truncated)
                }
                guard frame.kind == .chunk, let bytes = frame.bytes, (1...65_536).contains(bytes.count) else {
                    throw CLIError("Expected a bounded input chunk")
                }
                total += bytes.count
            }
        }
        let truncated = try await Task.detached {
            try CLIShellClient.exchange(helper, id: id, request: .init(stdin: true), input: reader.fileDescriptor)
        }.value
        let received = try await peer.value
        XCTAssertTrue(truncated)
        XCTAssertEqual(received.0, limit)
        XCTAssertEqual(received.1, true)
    }

    func testRendezvousRejectsAFileOutsideItsPrivateDirectory() throws {
        let fake = directory.appendingPathComponent(UUID().uuidString + ".litehandoff")
        try Data().write(to: fake)
        XCTAssertThrowsError(try CLIRendezvous.verify(marker: fake))
    }

    func testReceiverRejectsAnotherInvocationID() throws {
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        let writer = CLISocket(adopting: fds[0])
        let reader = CLISocket(adopting: fds[1])
        try reader.setTimeout(seconds: 2)
        try writer.send(.init(kind: .accepted, id: UUID()))
        XCTAssertThrowsError(try reader.receive(for: UUID()))
    }
}
