import Foundation

struct JSONRPCFramer {
    private static let separator = Data([13, 10, 13, 10])
    private static let maxHeaderBytes = 8 * 1024
    private static let maxBodyBytes = 128 * 1024 * 1024

    private var buffer = Data()
    private var contentLength: Int?

    mutating func append(_ chunk: Data) throws -> [Data] {
        buffer.append(chunk)
        var messages: [Data] = []
        var cursor = buffer.startIndex
        while cursor < buffer.endIndex {
            if contentLength == nil {
                guard let separator = buffer.range(of: Self.separator, in: cursor..<buffer.endIndex) else {
                    guard buffer.endIndex - cursor <= Self.maxHeaderBytes else {
                        throw LSPConnectionError.invalidFrame
                    }
                    break
                }
                guard separator.lowerBound - cursor <= Self.maxHeaderBytes,
                      let header = String(data: buffer[cursor..<separator.lowerBound], encoding: .ascii) else {
                    throw LSPConnectionError.invalidFrame
                }
                contentLength = try Self.parseLength(header)
                cursor = separator.upperBound
            }
            guard let length = contentLength, buffer.endIndex - cursor >= length else { break }
            messages.append(Data(buffer[cursor..<(cursor + length)]))
            cursor += length
            contentLength = nil
        }
        if cursor != buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<cursor) }
        return messages
    }

    static func frame(_ payload: Data) -> Data {
        var framed = Data("Content-Length: \(payload.count)\r\n\r\n".utf8)
        framed.append(payload)
        return framed
    }

    private static func parseLength(_ header: String) throws -> Int {
        var length: Int?
        for line in header.components(separatedBy: "\r\n") {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw LSPConnectionError.invalidFrame }
            if pair[0].lowercased() == "content-length" {
                let value = pair[1].trimmingCharacters(in: .whitespaces)
                guard length == nil, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(value), (1...maxBodyBytes).contains(count) else {
                    throw LSPConnectionError.invalidFrame
                }
                length = count
            }
        }
        guard let length else { throw LSPConnectionError.invalidFrame }
        return length
    }
}

protocol JSONRPCTransportProtocol: Sendable {
    var incoming: AsyncThrowingStream<Data, Error> { get }
    func send(_ payload: Data) throws
    func finish() async
}

// Foundation's Process owns the child; separate queues drive stdout, stderr,
// and ordered stdin writes so pipe backpressure cannot suspend the UI.
final class JSONRPCTransport: JSONRPCTransportProtocol, @unchecked Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let process = Process()
    private let onLog: @Sendable (String) -> Void
    private let input: FileHandle
    private let outputSource: DispatchSourceRead
    private let errorSource: DispatchSourceRead
    private let writes = DispatchQueue(label: "LiteEdit.LSP.stdin")
    private let state = NSLock()
    private var closing = false
    private var stderr = Data()
    // Accessed only by the stderr dispatch source.
    private var partialLog = Data()
    // Accessed only by the stdout dispatch source.
    private var framer = JSONRPCFramer()

    init(executable: URL, arguments: [String] = [], directory: URL, environment: [String: String],
         onLog: @escaping @Sendable (String) -> Void = { _ in }) throws {
        let stream = AsyncThrowingStream<Data, Error>.makeStream()
        incoming = stream.stream
        continuation = stream.continuation
        self.onLog = onLog
        let stdin = Pipe()
        let stdout = Pipe()
        let error = Pipe()
        input = stdin.fileHandleForWriting
        let output = stdout.fileHandleForReading
        let errors = error.fileHandleForReading
        outputSource = DispatchSource.makeReadSource(fileDescriptor: output.fileDescriptor,
                                                      queue: DispatchQueue(label: "LiteEdit.LSP.stdout"))
        errorSource = DispatchSource.makeReadSource(fileDescriptor: errors.fileDescriptor,
                                                     queue: DispatchQueue(label: "LiteEdit.LSP.stderr"))
        outputSource.setCancelHandler { try? output.close() }
        errorSource.setCancelHandler { try? errors.close() }

        // A server that exits while we write should report EPIPE to the client.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = error
        do {
            try process.run()
        } catch {
            outputSource.cancel()
            errorSource.cancel()
            outputSource.resume()
            errorSource.resume()
            throw error
        }

        outputSource.setEventHandler { [weak self] in self?.readOutput(output) }
        errorSource.setEventHandler { [weak self] in self?.readError(errors) }
        outputSource.resume()
        errorSource.resume()
    }

    deinit {
        outputSource.cancel()
        errorSource.cancel()
        if process.isRunning { process.terminate() }
    }

    func send(_ payload: Data) throws {
        try state.withLock {
            guard !closing else { throw LSPConnectionError.disconnected(nil) }
            writes.async { [self] in
                do {
                    try input.write(contentsOf: JSONRPCFramer.frame(payload))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func readOutput(_ handle: FileHandle) {
        do {
            let chunk = try Self.readChunk(handle)
            if chunk.isEmpty {
                let detail = state.withLock { String(decoding: stderr, as: UTF8.self) }
                continuation.finish(throwing: LSPConnectionError.disconnected(detail))
                outputSource.cancel()
                return
            }
            for payload in try framer.append(chunk) { continuation.yield(payload) }
        } catch {
            continuation.finish(throwing: error)
            outputSource.cancel()
        }
    }

    private func readError(_ handle: FileHandle) {
        guard let chunk = try? Self.readChunk(handle), !chunk.isEmpty else {
            publishLog(partialLog)
            partialLog.removeAll()
            errorSource.cancel()
            return
        }
        state.withLock {
            stderr.append(chunk)
            let excess = stderr.count - 8 * 1024
            if excess > 0 { stderr.removeFirst(excess) }
        }
        if let newline = chunk.lastIndex(of: 0x0A) {
            partialLog.append(chunk[...newline])
            publishLog(partialLog)
            partialLog = Data(chunk.dropFirst(newline + 1))
        } else {
            partialLog.append(chunk)
            if partialLog.count >= 8 * 1024 {
                publishLog(partialLog)
                partialLog.removeAll(keepingCapacity: true)
            }
        }
    }

    private func publishLog(_ data: Data) {
        guard !data.isEmpty else { return }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !message.isEmpty { onLog(message) }
    }

    private static func readChunk(_ handle: FileHandle) throws -> Data {
        var bytes = Data(count: 64 * 1024)
        let count = bytes.withUnsafeMutableBytes {
            read(handle.fileDescriptor, $0.baseAddress, $0.count)
        }
        if count < 0 {
            if errno == EINTR { return try readChunk(handle) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        bytes.count = count
        return bytes
    }

    func finish() async {
        state.withLock {
            if !closing {
                closing = true
                writes.async { [input] in try? input.close() }
            }
        }
        await waitForExit()
        if process.isRunning {
            process.terminate()
            await waitForExit()
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            await waitForExit()
        }
        outputSource.cancel()
        errorSource.cancel()
        continuation.finish()
    }

    private func waitForExit() async {
        for _ in 0..<20 {
            guard process.isRunning else { return }
            await withCheckedContinuation { continuation in
                writesDelay.asyncAfter(deadline: .now() + .milliseconds(25)) { continuation.resume() }
            }
        }
    }

    private var writesDelay: DispatchQueue { DispatchQueue.global(qos: .utility) }
}
