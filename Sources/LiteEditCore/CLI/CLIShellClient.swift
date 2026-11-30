import Foundation

package enum CLIShellClient {
    /// The CLI owns the receiving socket; request data is sent only after the
    /// application proves that it received this invocation's LaunchServices event.
    package static func exchange(
        _ socket: CLISocket, id: UUID, request: CLIRequest, input: Int32 = STDIN_FILENO,
        accepted: () -> Void = {}
    ) throws -> Bool {
        _ = try receive(socket, id: id, expecting: .hello)
        try socket.send(.init(kind: .request, id: id, request: request))
        _ = try receive(socket, id: id, expecting: .accepted)
        accepted()
        try socket.setTimeout(seconds: 0)
        let truncated = request.stdin ? try stream(socket, id: id, input: input) : false
        _ = try receive(socket, id: id, expecting: .finished)
        return truncated
    }

    private static func receive(_ socket: CLISocket, id: UUID, expecting kind: CLIFrame.Kind) throws -> CLIFrame {
        let response = try socket.receive(for: id)
        if response.kind == .failure { throw CLIError(response.message ?? "LiteEdit could not open the request.") }
        guard response.kind == kind else { throw CLIError("LiteEdit sent an unexpected response.") }
        return response
    }

    private static func stream(_ socket: CLISocket, id: UUID, input: Int32) throws -> Bool {
        var buffer = Data(count: CLIFrame.chunkBytes)
        var total = 0
        while true {
            var ready = [pollfd(fd: socket.descriptor, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: input, events: Int16(POLLIN), revents: 0)]
            let count = poll(&ready, nfds_t(ready.count), -1)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw CLISocket.systemError("Cannot wait for standard input") }
            if ready[0].revents != 0 {
                _ = try receive(socket, id: id, expecting: .finished)
                throw CLIError("The standard input tab was closed before end of input.")
            }
            guard ready[1].revents != 0 else { continue }
            let available = CLIFrame.stdinLimit - total
            let readCount = buffer.withUnsafeMutableBytes {
                read(input, $0.baseAddress, min($0.count, available + 1))
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount >= 0 else { throw CLISocket.systemError("Cannot read standard input") }
            let size = min(readCount, available)
            if size > 0 {
                try socket.send(.init(kind: .chunk, id: id, bytes: Data(buffer.prefix(size))))
                total += size
            }
            if readCount == 0 || size < readCount {
                let truncated = readCount > 0
                try socket.send(.init(kind: .eof, id: id, truncated: truncated))
                return truncated
            }
        }
    }
}
