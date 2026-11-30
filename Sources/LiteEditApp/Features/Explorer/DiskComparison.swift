import Foundation
import LiteEditGit

enum DiskComparison {
    nonisolated static func diff(disk: String, local: String) async throws -> [GitFileDiff] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(disk.utf8).write(to: root.appendingPathComponent("disk"))
        try Data(local.utf8).write(to: root.appendingPathComponent("local"))
        let result = try await GitCommandRunner().run([
            "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--src-prefix=a/",
            "--dst-prefix=b/", "--text", "--", "disk", "local",
        ], cwd: root, acceptedExitStatuses: [0, 1])
        return try GitDiff.parse(result.stdout)
    }
}
