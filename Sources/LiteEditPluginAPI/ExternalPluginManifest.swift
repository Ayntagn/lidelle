import Foundation
import LiteEditCore

package struct ExternalPluginManifest: Decodable, Equatable, Sendable {
    package enum Input: String, Decodable, Sendable { case none, selection, document }

    package enum Output: String, Decodable, Sendable {
        case drawer, replaceSelection, replaceDocument, review

        package var editsDocument: Bool { self == .replaceSelection || self == .replaceDocument }
    }

    package struct Command: Decodable, Equatable, Sendable {
        package let id: String
        package let title: String
        package let keywords: [String]?
        package let executable: String
        package let arguments: [String]?
        package let languages: [String]?
        package let input: Input?
        package let output: Output?
        package let timeoutSeconds: Double?

        package var timeout: TimeInterval { min(60, max(1, timeoutSeconds ?? 10)) }
        package var inputMode: Input { input ?? .none }
        package var outputMode: Output { output ?? .drawer }

        package func registryID(pluginID: String) -> CommandID { CommandID("ext.\(pluginID).\(id)") }

        // A bare name may refer to a file in the plugin folder or a PATH entry.
        // A path containing a slash is either rooted at the plugin or absolute.
        package func localExecutable(in directory: URL) throws -> URL {
            guard !executable.isEmpty, !executable.utf8.contains(0) else {
                throw ValidationError.executable(executable)
            }
            if executable.hasPrefix("/") {
                return URL(fileURLWithPath: executable).resolvingSymlinksInPath()
            }
            guard !executable.split(separator: "/").contains("..") else {
                throw ValidationError.executable(executable)
            }
            let root = directory.resolvingSymlinksInPath()
            let candidate = root.appendingPathComponent(executable).resolvingSymlinksInPath()
            guard Self.isInside(candidate, root) else { throw ValidationError.executable(executable) }
            return candidate
        }

        fileprivate static func isInside(_ url: URL, _ directory: URL) -> Bool {
            let path = directory.path
            return url.path.hasPrefix(path.hasSuffix("/") ? path : path + "/") && url.path != path
        }
    }

    package enum ValidationError: LocalizedError {
        case manifest
        case schema(Int)
        case pluginID(String)
        case command(String)
        case executable(String)

        package var errorDescription: String? {
            switch self {
            case .manifest: return L10n.text("Expected a valid plugin.json file of at most 64 KiB.")
            case let .schema(version): return L10n.format("Unsupported plugin schema version %ld.", version)
            case let .pluginID(id): return L10n.format("Invalid or duplicate plugin ID “%@”.", id)
            case let .command(id): return L10n.format("Invalid or duplicate plugin command “%@”.", id)
            case let .executable(path): return L10n.format("Invalid plugin executable “%@”.", path)
            }
        }
    }

    package let schemaVersion: Int
    package let id: String
    package let title: String
    package let version: String
    package let summary: String?
    package let enabledByDefault: Bool?
    package let requires: [String]?
    package let supportsIdleUnload: Bool?
    package let commands: [Command]

    package static func load(from directory: URL) throws -> Self {
        let root = directory.resolvingSymlinksInPath()
        let url = root.appendingPathComponent("plugin.json").resolvingSymlinksInPath()
        let limit = 64 * 1024
        guard Command.isInside(url, root),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= limit else {
            throw ValidationError.manifest
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw ValidationError.manifest
        }
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        try manifest.validate(in: root)
        return manifest
    }

    private func validate(in root: URL) throws {
        guard schemaVersion == 1 else { throw ValidationError.schema(schemaVersion) }
        guard Self.validID(id, allowsDots: true), ModuleID(rawValue: id) == nil else {
            throw ValidationError.pluginID(id)
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !commands.isEmpty,
              requires?.allSatisfy({ Self.validID($0, allowsDots: true) }) ?? true else {
            throw ValidationError.manifest
        }
        var ids: Set<String> = []
        for command in commands {
            guard Self.validID(command.id, allowsDots: false), ids.insert(command.id).inserted,
                  !command.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  command.arguments?.allSatisfy({ !$0.utf8.contains(0) }) ?? true,
                  command.languages?.allSatisfy({ DocumentLanguage(rawValue: $0) != nil }) ?? true else {
                throw ValidationError.command(command.id)
            }
            _ = try command.localExecutable(in: root)
        }
    }

    private static func validID(_ id: String, allowsDots: Bool) -> Bool {
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard let first = id.utf8.first, isAlphanumeric(first) else { return false }
        return id.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 || (allowsDots && $0 == 46) }
    }
}
