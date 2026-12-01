import Foundation

/// Runs a child with concurrent, bounded I/O on a worker queue.
package enum CommandProcess {
    package struct Output: Sendable {
        package let stdout: Data
        package let stderr: Data
        package let status: Int32
    }

    package enum Limit: Error {
        case timedOut
        case output
    }

    package static func run(executable: URL, arguments: [String], directory: URL?, environment: [String: String]?,
                            input: String, timeout: TimeInterval, outputLimit: Int) async throws -> Output {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try execute(executable: executable, arguments: arguments, directory: directory,
                                    environment: environment, input: Data(input.utf8), timeout: timeout,
                                    outputLimit: outputLimit, cancellation: cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }

        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private static func execute(executable: URL, arguments: [String], directory: URL?, environment: [String: String]?,
                                input: Data, timeout: TimeInterval, outputLimit: Int, cancellation: Cancellation) throws -> Output {
        try cancellation.check()
        let started = ProcessInfo.processInfo.systemUptime
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        let writer = stdin.fileHandleForWriting
        let output = stdout.fileHandleForReading
        let error = stderr.fileHandleForReading
        var completed = false
        defer {
            let pid = process.processIdentifier
            if !completed {
                // On macOS Process creates a new process group. Descendants
                // may still hold the pipes after the group leader has exited.
                if killpg(pid, SIGKILL) != 0, process.isRunning { kill(pid, SIGKILL) }
            }
            try? writer.close()
            try? output.close()
            try? error.close()
        }
        // Poll all three pipes so a child can emit output before it consumes stdin.
        let handles = [writer, output, error]
        var descriptors = handles.enumerated().map { index, handle in
            pollfd(fd: handle.fileDescriptor, events: Int16(index == 0 ? POLLOUT : POLLIN), revents: 0)
        }
        for descriptor in descriptors {
            guard fcntl(descriptor.fd, F_SETFL, O_NONBLOCK) >= 0 else { throw ioError() }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) >= 0 else { throw ioError() }

        var sent = 0
        var buffers = [Data(), Data()]
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            try cancellation.check()
            let remaining = timeout - (ProcessInfo.processInfo.systemUptime - started)
            guard remaining > 0 else { throw Limit.timedOut }
            if descriptors[0].fd >= 0, sent == input.count {
                try writer.close()
                descriptors[0].fd = -1
            }
            if descriptors[1].fd < 0, descriptors[2].fd < 0, !process.isRunning { break }
            let wait = Int32(min(20, max(1, (remaining * 1_000).rounded(.up))))
            if poll(&descriptors, nfds_t(descriptors.count), wait) < 0 {
                if errno == EINTR { continue }
                throw ioError()
            }
            if descriptors[0].revents != 0 {
                let written = input.withUnsafeBytes { bytes in
                    write(descriptors[0].fd, bytes.baseAddress!.advanced(by: sent), min(16_384, input.count - sent))
                }
                if written > 0 { sent += written }
                else if errno == EPIPE {
                    try writer.close()
                    descriptors[0].fd = -1
                } else if errno != EAGAIN, errno != EINTR { throw ioError() }
            }
            for index in 1...2 where descriptors[index].revents != 0 {
                let count = read(descriptors[index].fd, &chunk, chunk.count)
                if count > 0 {
                    guard count <= outputLimit - buffers[0].count - buffers[1].count else { throw Limit.output }
                    buffers[index - 1].append(contentsOf: chunk.prefix(count))
                } else if count == 0 {
                    descriptors[index].fd = -1
                } else if errno != EAGAIN, errno != EINTR { throw ioError() }
            }
        }
        completed = true
        return Output(stdout: buffers[0], stderr: buffers[1], status: process.terminationStatus)
    }

    private static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
