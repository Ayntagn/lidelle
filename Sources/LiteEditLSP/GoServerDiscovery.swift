import Foundation
import LiteEditCore

// Search local installation directories and the inherited absolute PATH. Tools
// explicitly chosen in Settings may live elsewhere, including inside a project.
enum LanguageServerDiscovery {
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    static func executable(preset: LanguageServerPreset?, configuredPath: String?, environment: [String: String],
                           excludedRoots: [URL] = []) async -> URL? {
        if let configuredPath, !configuredPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return executable(at: (configuredPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .expandingTildeInPath)
        }
        guard let preset else { return nil }
        let directories = installDirectories(environment)
        for directory in directories {
            guard let candidate = executable(at: directory + "/" + preset.rawValue),
                  outside(candidate, excludedRoots: excludedRoots) else { continue }
            return candidate
        }
        guard preset == .sourcekitLSP,
              let candidate = await findSourceKit(environment: environment),
              outside(candidate, excludedRoots: excludedRoots) else { return nil }
        return candidate
    }

    static func launchEnvironment(_ environment: [String: String], executable: URL, excludedRoots: [URL]) -> [String: String] {
        var result = environment
        var seen = Set<String>()
        let directories = [executable.deletingLastPathComponent().path] + installDirectories(environment)
        result["PATH"] = directories.filter {
            seen.insert($0).inserted &&
            outside(URL(fileURLWithPath: $0, isDirectory: true), excludedRoots: excludedRoots)
        }.joined(separator: ":")
        return result
    }

    private static func installDirectories(_ environment: [String: String]) -> [String] {
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let tools = (environment["GOPATH"] ?? "").split(separator: ":").map { String($0) + "/bin" }
        let developerFolders = [
            environment["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer",
            "/Library/Developer/CommandLineTools",
        ].compactMap { $0 }
        let xcode = developerFolders.flatMap { [
            $0 + "/Toolchains/XcodeDefault.xctoolchain/usr/bin", $0 + "/usr/bin",
        ] }
        let standard = [
            home.appendingPathComponent("go/bin").path, home.appendingPathComponent(".cargo/bin").path,
            home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
            "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        let goBin: [String] = environment["GOBIN"].map { [$0] } ?? []
        let directories = inherited + goBin + tools + standard + xcode
        return directories.filter { $0.hasPrefix("/") }
    }

    private static func outside(_ url: URL, excludedRoots: [URL]) -> Bool {
        let resolved = LSPFileURI.canonicalURL(url)
        return !excludedRoots.contains { url.standardizedFileURL.isInside($0) || resolved.isInside($0) }
    }

    private static func executable(at path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        // Keep the invoked basename so rustup and similar executable shims dispatch correctly.
        return url
    }

    private static func findSourceKit(environment: [String: String]) async -> URL? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probeSourceKit(environment: environment))
            }
        }
    }

    private static func probeSourceKit(environment: [String: String]) -> URL? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "sourcekit-lsp"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        for _ in 0..<100 {
            if !process.isRunning {
                guard process.terminationStatus == 0,
                      let data = try? output.fileHandleForReading.read(upToCount: 8192) else { return nil }
                return executable(at: String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.terminate()
        return nil
    }
}

enum GoServerDiscovery {
    static func executable(configuredPath: String?, environment: [String: String]) async -> URL? {
        await LanguageServerDiscovery.executable(preset: .gopls, configuredPath: configuredPath, environment: environment)
    }
}
