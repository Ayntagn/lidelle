import Foundation

enum GoServerDiscovery {
    private static let shellProbe = ShellProbe()
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    private static let fallbackDirectories = [
        "/Users/tangyan/go/bin", home.appendingPathComponent("go/bin").path,
        "/opt/homebrew/bin", "/usr/local/go/bin", "/usr/local/bin",
    ]

    static func executable(configuredPath: String?, environment: [String: String]) async -> URL? {
        if let path = configuredPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
           let executable = executable(at: (path as NSString).expandingTildeInPath) {
            return executable
        }
        let pathDirectories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in pathDirectories + fallbackDirectories {
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("gopls")
            if let executable = executable(at: url.path) { return executable }
        }
        return await shellProbe.get().executable
    }

    static func launchEnvironment(_ environment: [String: String], executable: URL) async -> [String: String] {
        var result = environment
        var seen = Set<String>()
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var directories = inherited + [executable.deletingLastPathComponent().path] + fallbackDirectories
            + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        if !directories.contains(where: { GoServerDiscovery.executable(at: $0 + "/go") != nil }) {
            directories += await shellProbe.get().path
        }
        result["PATH"] = directories.filter { seen.insert($0).inserted }.joined(separator: ":")
        return result
    }

    private static func executable(at path: String) -> URL? {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private struct ShellEnvironment: Sendable {
        var executable: URL?
        var path: [String] = []
    }

    private actor ShellProbe {
        private var result: Task<ShellEnvironment, Never>?

        func get() async -> ShellEnvironment {
            if let result { return await result.value }
            let probe = Task {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: Self.run())
                    }
                }
            }
            result = probe
            return await probe.value
        }

        private static func run() -> ShellEnvironment {
            let process = Process()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("lite-gopls-\(UUID())")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return ShellEnvironment() }
            defer { try? FileManager.default.removeItem(at: url) }
            guard let sink = try? FileHandle(forUpdating: url) else { return ShellEnvironment() }
            defer { try? sink.close() }
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            let prefix = "liteedit-path="
            process.arguments = ["-lc", """
                printf '%s%s\\n' '\(prefix)' "$PATH"
                command -v gopls
                """]
            process.standardOutput = sink
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return ShellEnvironment() }
            wait(for: process, polls: 100)
            guard !process.isRunning else {
                process.terminate()
                wait(for: process, polls: 10)
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                return ShellEnvironment()
            }
            let limit = 64 * 1024
            guard let end = try? sink.seekToEnd() else { return ShellEnvironment() }
            try? sink.seek(toOffset: end > limit ? end - UInt64(limit) : 0)
            guard let data = try? sink.read(upToCount: limit) else { return ShellEnvironment() }
            var discovered = ShellEnvironment()
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                if line.hasPrefix(prefix) {
                    discovered.path = line.dropFirst(prefix.count).split(separator: ":").map(String.init)
                } else if line.hasPrefix("/"), process.terminationStatus == 0,
                          let executable = GoServerDiscovery.executable(at: String(line)),
                          executable.lastPathComponent == "gopls" {
                    discovered.executable = executable
                }
            }
            return discovered
        }

        private static func wait(for process: Process, polls: Int) {
            for _ in 0..<polls {
                guard process.isRunning else { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }
}
