import Foundation

package struct ExternalFormatterService: Sendable {
    package enum Tool: String, CaseIterable, Sendable {
        case gofmt, rustfmt, prettier, black, ruff

    }

    package struct Invocation: Sendable {
        package let executable: URL
        package let arguments: [String]
        package let directory: URL?
        fileprivate var environment: [String: String]?

        package init(executable: URL, arguments: [String] = [], directory: URL? = nil) {
            self.executable = executable
            self.arguments = arguments
            self.directory = directory
        }
    }

    package enum Failure: LocalizedError, Sendable {
        case unavailable(String)
        case timedOut
        case outputLimit
        case invalidUTF8
        case unsuccessful(Int32, String)

        package var errorDescription: String? {
            switch self {
            case .unavailable(let tools): return "Formatter unavailable. Install or configure \(tools)."
            case .timedOut: return "The formatter exceeded its time limit."
            case .outputLimit: return "The formatter exceeded its output limit."
            case .invalidUTF8: return "The formatter returned invalid UTF-8."
            case .unsuccessful(let status, let details):
                let message = "Formatter exited with status \(status)."
                return details.isEmpty ? message : "\(message) \(details)"
            }
        }
    }

    private let timeout: TimeInterval
    private let outputLimit: Int

    package init(timeout: TimeInterval = 5, outputLimit: Int = 16 * 1024 * 1024) {
        self.timeout = timeout
        self.outputLimit = outputLimit
    }

    package static func tools(for language: DocumentLanguage) -> [Tool] {
        switch language {
        case .go: return [.gofmt]
        case .rust: return [.rustfmt]
        case .typescript, .javascript, .json, .jsonc, .css, .scss, .html, .markdown: return [.prettier]
        case .python: return [.black, .ruff]
        default: return []
        }
    }

    package func format(
        _ document: Document, workspace: URL?, overrides: [Tool: String] = [:]
    ) async throws -> String {
        guard document.allowsLanguageAutomation else { throw Failure.unavailable(document.language.displayName) }
        let tools = Self.tools(for: document.language)
        let directory = document.fileURL?.deletingLastPathComponent() ?? workspace
        let file = document.fileURL?.path ?? Self.virtualPath(for: document.language, in: directory)
        let editorConfig = document.editorConfig
        let projectRoots = [workspace, directory].compactMap { $0?.resolvingSymlinksInPath().path }
        let directories = Self.searchDirectories(excluding: projectRoots)
        for tool in tools {
            guard let executable = Self.discover(tool, override: overrides[tool], directories: directories, excluding: projectRoots) else {
                continue
            }
            let arguments: [String]
            switch tool {
            case .gofmt: arguments = []
            case .rustfmt: arguments = ["--emit", "stdout", "--edition", "2021"]
            case .prettier:
                // Automatic discovery must not load executable project configuration.
                let config = overrides[tool] == nil ? ["--no-config", "--no-editorconfig"] : []
                var indentation: [String] = []
                if let style = editorConfig?.indentStyle { indentation.append(style == .tab ? "--use-tabs" : "--no-use-tabs") }
                if let width = editorConfig?.indentSize ?? editorConfig?.tabWidth {
                    indentation += ["--tab-width", String(width)]
                }
                if let ending = editorConfig?.endOfLine { indentation += ["--end-of-line", ending.rawValue] }
                arguments = config + indentation + ["--stdin-filepath", file]
            case .black: arguments = ["--quiet", "--stdin-filename", file, "-"]
            case .ruff: arguments = ["format", "--stdin-filename", file, "-"]
            }
            var invocation = Invocation(executable: executable, arguments: arguments, directory: directory)
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = directories.joined(separator: ":")
            invocation.environment = environment
            var result = try await run(invocation, input: document.content)
            if editorConfig?.endOfLine == nil,
               !result.utf8.elementsEqual(document.content.utf8), Self.usesCRLF(document.content) {
                result = result.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\n", with: "\r\n")
            }
            return editorConfig?.applyingSavePolicy(to: result) ?? result
        }
        let names = tools.isEmpty ? document.language.displayName : tools.map(\.rawValue).joined(separator: " or ")
        throw Failure.unavailable(names)
    }

    private static func discover(
        _ tool: Tool, override: String?, directories: [String], excluding roots: [String]
    ) -> URL? {
        let fm = FileManager.default
        if let override {
            let path = (override as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), fm.isExecutableFile(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        for directory in directories {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(tool.rawValue)
            if fm.isExecutableFile(atPath: candidate.path), !isInsideProject(candidate.resolvingSymlinksInPath().path, roots: roots) {
                return candidate
            }
        }
        return nil
    }

    private static func searchDirectories(excluding roots: [String]) -> [String] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = path.split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", home + "/go/bin", home + "/.cargo/bin"]
        var seen: Set<String> = []
        return candidates.filter { path in
            guard path.hasPrefix("/"), seen.insert(path).inserted else { return false }
            let resolved = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
            return !isInsideProject(resolved, roots: roots)
        }
    }

    private static func isInsideProject(_ path: String, roots: [String]) -> Bool {
        roots.contains { $0 != "/" && (path == $0 || path.hasPrefix($0 + "/")) }
    }

    private static func usesCRLF(_ source: String) -> Bool {
        var previous: UInt8 = 0
        var hasCRLF = false
        for byte in source.utf8 {
            if byte == 10 {
                guard previous == 13 else { return false }
                hasCRLF = true
            }
            previous = byte
        }
        return hasCRLF
    }

    private static func virtualPath(for language: DocumentLanguage, in directory: URL?) -> String {
        let ext: String
        switch language {
        case .typescript: ext = "ts"
        case .javascript: ext = "js"
        case .markdown: ext = "md"
        case .python: ext = "py"
        default: ext = language.rawValue
        }
        let name = "untitled.\(ext)"
        return directory?.appendingPathComponent(name).path ?? name
    }

    package func run(_ invocation: Invocation, input: String) async throws -> String {
        let result: CommandProcess.Output
        do {
            result = try await CommandProcess.run(executable: invocation.executable, arguments: invocation.arguments,
                                                  directory: invocation.directory, environment: invocation.environment,
                                                  input: input, timeout: timeout, outputLimit: outputLimit)
        } catch CommandProcess.Limit.timedOut {
            throw Failure.timedOut
        } catch CommandProcess.Limit.output {
            throw Failure.outputLimit
        }
        if result.status != 0 {
            let details = String(decoding: result.stderr.prefix(2_048), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.unsuccessful(result.status, details)
        }
        // Foundation's UTF-8 initializer consumes a leading BOM. Validate
        // first and decode it as content so output identity stays byte-exact.
        guard let validated = String(data: result.stdout, encoding: .utf8) else { throw Failure.invalidUTF8 }
        return result.stdout.starts(with: [239, 187, 191]) ? "\u{FEFF}" + validated : validated
    }
}
