import Darwin
import Foundation

public enum GitError: LocalizedError, Sendable {
    case executableNotFound
    case launchFailed(executable: String, message: String)
    case ioFailed(message: String)
    case commandFailed(arguments: [String], status: Int32, stderr: String)
    case malformedOutput(String)
    case watcherFailed
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "Git could not be found."
        case let .launchFailed(executable, message):
            return "Could not run \(executable). \(message)"
        case let .ioFailed(message):
            return "Could not read or write Git command data. \(message)"
        case let .commandFailed(arguments, status, stderr):
            return stderr.isEmpty ? "Git \(arguments.first ?? "command") exited with status \(status)." : stderr
        case let .malformedOutput(message):
            return "Could not read Git output. \(message)"
        case .watcherFailed:
            return "Could not watch the Git repository for changes."
        case .cancelled:
            return "The Git command was cancelled."
        }
    }
}

public struct GitCommandResult: Sendable {
    public let exitStatus: Int32
    public let stdout: Data
    public let stderr: Data
}

public struct GitCommandRunner: Sendable {
    private let executableURL: URL?
    private let environment: [String: String]

    public init(executableURL: URL? = nil, environment: [String: String] = [:]) {
        var commandEnvironment = ProcessInfo.processInfo.environment
        commandEnvironment["LC_ALL"] = "C"
        commandEnvironment["GIT_TERMINAL_PROMPT"] = "0"
        commandEnvironment["GIT_OPTIONAL_LOCKS"] = "0"
        commandEnvironment.merge(environment) { _, override in override }
        self.environment = commandEnvironment
        self.executableURL = executableURL ?? Self.findGit(path: commandEnvironment["PATH"])
    }

    public func run(
        _ arguments: [String],
        cwd: URL,
        input: Data? = nil,
        acceptedExitStatuses: Set<Int32> = [0]
    ) async throws -> GitCommandResult {
        guard !Task.isCancelled else { throw GitError.cancelled }
        guard let executableURL else { throw GitError.executableNotFound }

        let command = RunningCommand(executableURL: executableURL, cwd: cwd, arguments: arguments, environment: environment)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try command.start(input: input, continuation: continuation)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            command.cancel()
        }
        guard !Task.isCancelled else { throw GitError.cancelled }
        guard acceptedExitStatuses.contains(result.exitStatus) else {
            throw GitError.commandFailed(
                arguments: arguments,
                status: result.exitStatus,
                stderr: String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .newlines)
            )
        }
        return result
    }

    private static func findGit(path: String?) -> URL? {
        let preferred = ["/opt/homebrew/bin/git", "/usr/bin/git"]
        let pathCandidates = (path ?? "").split(separator: ":").map { String($0) + "/git" }
        return (preferred + pathCandidates)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}

private final class RunningCommand: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var cancelled = false
    private var launched = false
    private var stdout = Data()
    private var stderr = Data()
    private var ioError: GitError?

    init(executableURL: URL, cwd: URL, arguments: [String], environment: [String: String]) {
        process.executableURL = executableURL
        process.currentDirectoryURL = cwd
        process.arguments = arguments
        process.environment = environment
    }

    func start(input: Data?, continuation: CheckedContinuation<GitCommandResult, Error>) throws {
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = input.map { _ in Pipe() }
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        if let inputPipe {
            process.standardInput = inputPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let transfers = DispatchGroup()
        transfers.enter()
        process.terminationHandler = { _ in transfers.leave() }
        do {
            try launch()
        } catch {
            process.terminationHandler = nil
            transfers.leave()
            throw error
        }

        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async(group: transfers) {
            self.read(outputPipe.fileHandleForReading, standardError: false)
        }
        queue.async(group: transfers) {
            self.read(errorPipe.fileHandleForReading, standardError: true)
        }
        if let input, let inputPipe {
            queue.async(group: transfers) {
                self.write(input, to: inputPipe.fileHandleForWriting)
            }
        }

        transfers.notify(queue: queue) {
            continuation.resume(with: Result { try self.result() })
        }
    }

    private func result() throws -> GitCommandResult {
        try lock.withLock {
            if cancelled { throw GitError.cancelled }
            if let ioError, process.terminationStatus == 0 { throw ioError }
            return GitCommandResult(exitStatus: process.terminationStatus, stdout: stdout, stderr: stderr)
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if launched, process.isRunning {
                process.terminate()
            }
        }
    }

    private func launch() throws {
        try lock.withLock {
            guard !cancelled else { throw GitError.cancelled }
            do {
                try process.run()
                launched = true
            } catch {
                throw GitError.launchFailed(executable: process.executableURL?.path ?? "Git", message: error.localizedDescription)
            }
        }
    }

    private func read(_ handle: FileHandle, standardError: Bool) {
        defer { try? handle.close() }
        do {
            let data = try handle.readToEnd() ?? Data()
            lock.withLock {
                if standardError {
                    stderr = data
                } else {
                    stdout = data
                }
            }
        } catch {
            recordIOError(error)
        }
    }

    private func write(_ data: Data, to handle: FileHandle) {
        defer { try? handle.close() }
        // Git may exit before consuming stdin. Keep a closed pipe from signalling the app.
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try handle.write(contentsOf: data)
        } catch {
            recordIOError(error)
        }
    }

    private func recordIOError(_ error: Error) {
        lock.withLock {
            if ioError == nil { ioError = .ioFailed(message: error.localizedDescription) }
        }
    }
}
