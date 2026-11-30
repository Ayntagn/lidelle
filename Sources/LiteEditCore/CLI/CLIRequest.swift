import Foundation

package struct CLIRequest: Codable, Equatable, Sendable {
    package struct Target: Codable, Equatable, Sendable {
        package let path: String
        package let directory: Bool
        package let line: Int?
        package let column: Int?

        package init(path: String, directory: Bool = false, line: Int? = nil, column: Int? = nil) {
            self.path = path
            self.directory = directory
            self.line = line
            self.column = column
        }
    }

    package let targets: [Target]
    package let wait: Bool
    package let stdin: Bool

    package init(targets: [Target] = [], wait: Bool = false, stdin: Bool = false) {
        self.targets = targets
        self.wait = wait
        self.stdin = stdin
    }

    package var isValid: Bool {
        if stdin { return targets.isEmpty }
        return !targets.isEmpty && targets.count <= 1024 && (!wait || targets.contains { !$0.directory })
            && targets.allSatisfy {
                $0.path.hasPrefix("/") && !$0.path.utf8.contains(0) &&
                    ($0.line ?? 1) > 0 && ($0.column ?? 1) > 0 &&
                    ($0.column == nil || $0.line != nil) && (!$0.directory || $0.line == nil)
            }
    }
}

package enum CLIInvocation: Equatable, Sendable {
    case help, version, open(CLIRequest)
}

package enum CLIParser {
    package static func parse(_ arguments: [String], cwd: URL) throws -> CLIInvocation {
        var options = true
        var literal = false
        var wait = false
        var stdin = false
        var targets: [CLIRequest.Target] = []
        for argument in arguments {
            if options, argument == "--" {
                options = false
            } else if options, argument == "-" {
                guard !stdin else { throw CLIError("Standard input can be opened once per invocation.") }
                stdin = true
            } else if options, argument.hasPrefix("-") {
                switch argument {
                case "-h", "--help": return .help
                case "-v", "--version": return .version
                case "-w", "--wait": wait = true
                case "-l", "--literal": literal = true
                default: throw CLIError("Unknown option '\(argument)'. See lite --help.")
                }
            } else {
                targets.append(try target(argument, relativeTo: cwd, literal: literal))
            }
        }
        let request = CLIRequest(targets: targets, wait: wait, stdin: stdin)
        guard request.isValid else {
            throw CLIError("Specify one or more paths, or '-' for standard input. --wait requires a file or standard input.")
        }
        return .open(request)
    }

    private static func target(_ argument: String, relativeTo cwd: URL, literal: Bool) throws -> CLIRequest.Target {
        guard !argument.isEmpty, !argument.utf8.contains(0) else { throw CLIError("Invalid empty file path.") }
        func url(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: cwd).standardizedFileURL
        }
        func resolved(_ url: URL, line: Int? = nil, column: Int? = nil) throws -> CLIRequest.Target? {
            let values = try? url.resolvingSymlinksInPath().resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey, .isReadableKey])
            guard let values else { return nil }
            let directory = values.isDirectory == true
            guard values.isReadable == true, directory || values.isRegularFile == true else {
                throw CLIError("Cannot read '\(url.path)'. Check the path and its permissions.")
            }
            guard !directory || line == nil else { throw CLIError("A line location requires a file: '\(argument)'.") }
            return .init(path: url.path, directory: directory, line: line, column: column)
        }
        let exact = url(argument)
        if let target = try resolved(exact) { return target }
        if !literal, let last = argument.lastIndex(of: ":"), last > argument.startIndex {
            let prefix = String(argument[..<last])
            let suffix = argument[argument.index(after: last)...]
            if let line = positiveNumber(suffix) {
                if let target = try resolved(url(prefix), line: line) { return target }
                if let second = prefix.lastIndex(of: ":"), second > prefix.startIndex,
                   let first = positiveNumber(prefix[prefix.index(after: second)...]),
                   let target = try resolved(url(String(prefix[..<second])), line: first, column: line) {
                    return target
                }
            }
            throw CLIError("Cannot open '\(argument)'. Use an existing path or file:line[:column] with positive numbers.")
        }
        throw CLIError("Path does not exist or cannot be read: '\(exact.path)'.")
    }

    private static func positiveNumber(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(value), number > 0 else { return nil }
        return number
    }
}

package struct CLIError: LocalizedError, Sendable {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package struct CLIFrame: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case hello, request, accepted, chunk, eof, finished, failure
    }

    package static let maxFrameBytes = 1024 * 1024
    package static let chunkBytes = 64 * 1024
    package static let stdinLimit = 16 * 1024 * 1024

    package let version: Int
    package let kind: Kind
    package let id: UUID
    package let request: CLIRequest?
    package let bytes: Data?
    package let truncated: Bool?
    package let message: String?

    package init(kind: Kind, id: UUID, request: CLIRequest? = nil, bytes: Data? = nil,
                 truncated: Bool? = nil, message: String? = nil) {
        version = 1
        self.kind = kind
        self.id = id
        self.request = request
        self.bytes = bytes
        self.truncated = truncated
        self.message = message
    }

    package static func encode(_ frame: Self) throws -> Data {
        let data = try JSONEncoder().encode(frame)
        guard data.count <= maxFrameBytes else { throw CLIError("Request is too large.") }
        return data
    }

    package static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxFrameBytes else { throw CLIError("Request is too large.") }
        let frame = try JSONDecoder().decode(Self.self, from: data)
        guard frame.version == 1 else { throw CLIError("Incompatible LiteEdit CLI protocol. Reinstall the bundled lite command.") }
        return frame
    }
}

/// Retains a partial UTF-8 sequence until the next chunk and substitutes U+FFFD for invalid input.
package struct CLIUTF8Stream: Sendable {
    private var tail = Data()

    package init() {}

    package mutating func decode(_ chunk: Data, finished: Bool = false) -> String {
        var buffer = tail
        buffer.append(chunk)
        tail.removeAll(keepingCapacity: true)
        if !finished, !buffer.isEmpty {
            var start = buffer.endIndex - 1
            while start > buffer.startIndex, buffer[start] & 0xC0 == 0x80,
                  buffer.endIndex - start < 4 { start -= 1 }
            let leading = buffer[start]
            let width: Int
            switch leading {
            case 0xC2...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            default: width = 0
            }
            if width > buffer.endIndex - start {
                tail = Data(buffer[start...])
                buffer.removeSubrange(start...)
            }
        }
        return String(decoding: buffer, as: UTF8.self)
    }
}
