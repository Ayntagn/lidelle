import Foundation

public struct GitBranch: Equatable, Sendable {
    public let name: String
    public let isCurrent: Bool
}

public struct GitRepository: Sendable {
    public let root: URL
    public let gitDirectory: URL
    public let commonDirectory: URL

    private let runner: GitCommandRunner

    public static func discover(at directory: URL, runner: GitCommandRunner? = nil) async throws -> GitRepository? {
        let runner = runner ?? GitCommandRunner()
        let root: URL
        do {
            root = try await resolve("--show-toplevel", cwd: directory, runner: runner)
        } catch GitError.commandFailed(_, 128, let stderr) where
            stderr.contains("not a git repository") || stderr.contains("must be run in a work tree") {
            return nil
        }
        async let gitDirectory = resolve("--absolute-git-dir", cwd: root, runner: runner)
        async let commonDirectory = resolve("--git-common-dir", cwd: root, runner: runner)
        return try await GitRepository(root: root, gitDirectory: gitDirectory, commonDirectory: commonDirectory, runner: runner)
    }

    public func status(includeIgnored: Bool = false) async throws -> GitStatus {
        var arguments = ["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--renames"]
        if includeIgnored { arguments.append("--ignored") }
        let result = try await runner.run(arguments, cwd: root)
        return try GitStatus.parse(result.stdout)
    }

    public func stageFile(_ path: String) async throws {
        try await stage(paths: [path])
    }

    public func stage(_ entry: GitStatusEntry) async throws {
        // An already-staged rename removed the source from the index. Stage any
        // subsequent worktree edits using the destination path only.
        let movesSource = entry.worktreeStatus == "R"
        try await stage(paths: entryPaths(entry, includeOriginal: movesSource))
    }

    public func stageAll() async throws {
        try await stage(paths: [])
    }

    public func unstageFile(_ path: String) async throws {
        try await unstage(paths: [path])
    }

    public func unstage(_ entry: GitStatusEntry) async throws {
        try await unstage(paths: entryPaths(entry, includeOriginal: entry.indexStatus == "R"))
    }

    public func unstageAll() async throws {
        try await unstage(paths: [])
    }

    public func commit(message: String) async throws {
        _ = try await runner.run(["commit", "--cleanup=verbatim", "-F", "-"], cwd: root, input: Data(message.utf8))
    }

    public func branches() async throws -> [GitBranch] {
        let result = try await runner.run(
            ["for-each-ref", "--sort=refname", "--format=%(HEAD) %(refname:lstrip=2)", "refs/heads/"],
            cwd: root
        )
        return String(decoding: result.stdout, as: UTF8.self)
            .split(separator: "\n")
            .map { GitBranch(name: String($0.dropFirst(2)), isCurrent: $0.first == "*") }
    }

    package func currentBranch() async throws -> String? {
        let result = try await runner.run(["symbolic-ref", "--quiet", "--short", "HEAD"],
                                          cwd: root, acceptedExitStatuses: [0, 1])
        guard result.exitStatus == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    public func checkout(branch: String) async throws {
        _ = try await runner.run(["switch", "--", branch], cwd: root)
    }

    public func createBranch(name: String, checkout: Bool = true) async throws {
        // `switch -c` uses a required option argument for the new branch name.
        let arguments = checkout ? ["switch", "-c", name] : ["branch", "--", name]
        _ = try await runner.run(arguments, cwd: root)
    }

    public func diff(for entry: GitStatusEntry, staged: Bool, context: Int = 3) async throws -> [GitFileDiff] {
        switch entry.kind {
        case .untracked where !staged:
            return try await untrackedDiff(for: entry)
        case .untracked, .ignored:
            return []
        case .unmerged where staged:
            return []
        default:
            return try await trackedDiff(staged: staged, context: context, paths: entryPaths(entry))
        }
    }

    package func relativePath(for file: URL) -> String? {
        let directory = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let path = directory.appendingPathComponent(file.lastPathComponent).standardizedFileURL.pathComponents
        let prefix = root.resolvingSymlinksInPath().pathComponents
        guard path.starts(with: prefix), path.count > prefix.count else { return nil }
        return path.dropFirst(prefix.count).joined(separator: "/")
    }

    package func worktreeDiff(for path: String, context: Int = 3) async throws -> [GitFileDiff] {
        let status = try await runner.run(
            ["--literal-pathspecs", "status", "--porcelain=v2", "-z", "--untracked-files=all", "--renames", "--", path],
            cwd: root)
        guard let entry = try GitStatus.parse(status.stdout).entries.first(where: { $0.path == path }),
              entry.isUnstaged else { return [] }
        return try await diff(for: entry, staged: false, context: context)
    }

    public func diff(staged: Bool, context: Int = 3) async throws -> [GitFileDiff] {
        try await trackedDiff(staged: staged, context: context, paths: [])
    }

    public func untrackedDiff(for entry: GitStatusEntry) async throws -> [GitFileDiff] {
        guard entry.kind == .untracked else { return [] }
        let result = try await runner.run(
            diffArguments(context: 3) + ["--no-index", "--", "/dev/null", entry.path],
            cwd: root,
            acceptedExitStatuses: [0, 1]
        )
        return try GitDiff.parse(result.stdout)
    }

    public func stageHunk(_ patch: Data) async throws {
        try await apply(patch, reverse: false)
    }

    public func stageHunk(_ hunk: GitDiffHunk, filePath: String) async throws {
        try await stageHunk(hunk.patchData(forFilePath: filePath))
    }

    public func unstageHunk(_ patch: Data) async throws {
        try await apply(patch, reverse: true)
    }

    public func unstageHunk(_ hunk: GitDiffHunk, filePath: String) async throws {
        try await unstageHunk(hunk.patchData(forFilePath: filePath, staged: true))
    }

    public func stageLines(_ lineIndices: IndexSet, in hunk: GitDiffHunk, filePath: String) async throws {
        try await apply(hunk.patchData(forLineIndices: lineIndices, filePath: filePath), reverse: false)
    }

    public func unstageLines(_ lineIndices: IndexSet, in hunk: GitDiffHunk, filePath: String) async throws {
        try await apply(hunk.patchData(forLineIndices: lineIndices, filePath: filePath, staged: true), reverse: true)
    }

    public func history(maxCount: Int = 200) async throws -> [GitCommit] {
        guard maxCount > 0 else { return [] }
        let format = "tformat:%H%x00%h%x00%P%x00%an%x00%ct%x00%D%x00%s"
        let result = try await runner.run(
            ["log", "--all", "--topo-order", "--max-count=\(maxCount)", "--decorate=short", "--no-color", "--no-show-signature",
             "--encoding=UTF-8", "-z", "--format=\(format)", "--"],
            cwd: root
        )
        return try GitHistory.parse(result.stdout)
    }

    public func commitDiff(hash: String) async throws -> [GitFileDiff] {
        guard GitHistory.isHex(hash), (4...64).contains(hash.utf8.count) else {
            throw GitError.malformedOutput("Invalid commit hash.")
        }
        let result = try await runner.run(
            diffArguments(command: "show", context: 3) +
                ["--format=", "--no-show-signature", "--diff-merges=first-parent", "\(hash)^{commit}", "--"],
            cwd: root
        )
        return try GitDiff.parse(result.stdout)
    }

    public func blame(path: String, contents: String? = nil) async throws -> [GitBlameLine] {
        var arguments = ["--literal-pathspecs", "blame", "--line-porcelain", "--encoding=UTF-8"]
        if contents != nil { arguments += ["--contents", "-"] }
        let result = try await runner.run(arguments + ["--", path], cwd: root, input: contents.map { Data($0.utf8) })
        return try GitBlame.parse(result.stdout)
    }

    private static func resolve(_ argument: String, cwd: URL, runner: GitCommandRunner) async throws -> URL {
        let result = try await runner.run(["rev-parse", "--path-format=absolute", argument], cwd: cwd)
        guard result.stdout.last == 0x0A,
              let path = String(data: result.stdout.dropLast(), encoding: .utf8),
              path.hasPrefix("/") else {
            throw GitError.malformedOutput("Expected an absolute repository path.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    private func entryPaths(_ entry: GitStatusEntry, includeOriginal: Bool = true) -> [String] {
        if includeOriginal, let original = entry.originalPath {
            return [entry.path, original]
        }
        return [entry.path]
    }

    private func stage(paths: [String]) async throws {
        _ = try await runner.run(["--literal-pathspecs", "add", "--all", "--"] + paths, cwd: root)
    }

    private func unstage(paths: [String]) async throws {
        let head = try await runner.run(
            ["rev-parse", "--verify", "--quiet", "HEAD"],
            cwd: root,
            acceptedExitStatuses: [0, 1]
        )
        let arguments: [String]
        if head.exitStatus == 0 {
            arguments = ["reset", "--quiet", "--"] + paths
        } else {
            // On an unborn branch the index holds additions only. Remove the index entries,
            // even when the worktree differs from what was staged.
            arguments = ["rm", "--cached", "--force", "--quiet", "-r", "--ignore-unmatch", "--"]
                + (paths.isEmpty ? ["."] : paths)
        }
        _ = try await runner.run(["--literal-pathspecs"] + arguments, cwd: root)
    }

    private func trackedDiff(staged: Bool, context: Int, paths: [String]) async throws -> [GitFileDiff] {
        // --ours gives a regular patch against stage 2 for conflicted files.
        let arguments = diffArguments(context: context) + [staged ? "--cached" : "--ours", "--"] + paths
        let result = try await runner.run(arguments, cwd: root)
        return try GitDiff.parse(result.stdout)
    }

    private func diffArguments(command: String = "diff", context: Int) -> [String] {
        [
            "--literal-pathspecs", "-c", "core.quotePath=true", "-c", "diff.suppressBlankEmpty=false", command,
            "--no-ext-diff", "--no-textconv", "--no-color", "--no-relative", "--word-diff=none",
            "--src-prefix=a/", "--dst-prefix=b/", "--find-renames", "--unified=\(max(0, context))",
            "--output-indicator-new=+", "--output-indicator-old=-", "--output-indicator-context= ",
        ]
    }

    private func apply(_ patch: Data, reverse: Bool) async throws {
        var arguments = ["apply", "--cached", "--unidiff-zero", "--whitespace=nowarn"]
        if reverse { arguments.append("-R") }
        arguments.append("-")
        _ = try await runner.run(arguments, cwd: root, input: patch)
    }
}
