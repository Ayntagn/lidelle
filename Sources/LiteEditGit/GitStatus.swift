import Foundation

public struct GitBranchStatus: Equatable, Sendable {
    public let head: String?
    public let oid: String?
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let isUnborn: Bool
    public let isDetached: Bool
}

public struct GitStatusEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ordinary
        case renamedOrCopied
        case unmerged
        case untracked
        case ignored
    }

    public let kind: Kind
    public let path: String
    public let originalPath: String?
    public let indexStatus: Character
    public let worktreeStatus: Character
    public let submoduleStatus: String?
    public let renameOrCopyScore: String?

    public var isStaged: Bool {
        switch kind {
        case .ordinary, .renamedOrCopied:
            return indexStatus != "."
        case .unmerged, .untracked, .ignored:
            return false
        }
    }

    public var isUnstaged: Bool {
        switch kind {
        case .ordinary, .renamedOrCopied:
            return worktreeStatus != "."
        case .untracked, .unmerged:
            return true
        case .ignored:
            return false
        }
    }
}

public struct GitStatus: Equatable, Sendable {
    public let branch: GitBranchStatus
    public let entries: [GitStatusEntry]

    public static func parse(_ data: Data) throws -> GitStatus {
        var head: String?
        var oid: String?
        var upstream: String?
        var ahead = 0
        var behind = 0
        var isUnborn = false
        var isDetached = false
        var entries: [GitStatusEntry] = []
        // The original path in a rename or copy is a second NUL-delimited field.
        var records = data.split(separator: 0, omittingEmptySubsequences: false).makeIterator()
        while let bytes = records.next(), !bytes.isEmpty {
            guard let first = bytes.first else { break }
            let marker = Character(UnicodeScalar(first))
            switch marker {
            case "#":
                let record = String(decoding: bytes, as: UTF8.self)
                let fields = record.split(separator: " ", maxSplits: 2)
                guard fields.count == 3 else {
                    throw GitError.malformedOutput("Invalid branch record.")
                }
                switch fields[1] {
                case "branch.oid":
                    isUnborn = fields[2] == "(initial)"
                    oid = isUnborn ? nil : String(fields[2])
                case "branch.head":
                    isDetached = fields[2] == "(detached)"
                    head = isDetached ? nil : String(fields[2])
                case "branch.upstream":
                    upstream = String(fields[2])
                case "branch.ab":
                    let counts = fields[2].split(separator: " ")
                    if counts.count == 2 {
                        ahead = Int(counts[0].dropFirst()) ?? 0
                        behind = Int(counts[1].dropFirst()) ?? 0
                    }
                default:
                    break
                }
            case "1":
                entries.append(try trackedEntry(bytes, kind: .ordinary, fieldCount: 9))
            case "2":
                guard let original = records.next(), !original.isEmpty else {
                    throw GitError.malformedOutput("Missing original path for rename or copy.")
                }
                entries.append(try trackedEntry(
                    bytes,
                    kind: .renamedOrCopied,
                    fieldCount: 10,
                    originalPath: String(decoding: original, as: UTF8.self)
                ))
            case "u":
                entries.append(try trackedEntry(bytes, kind: .unmerged, fieldCount: 11))
            case "?", "!":
                let path = bytes.dropFirst(2)
                guard bytes.dropFirst().first == 0x20, !path.isEmpty else {
                    throw GitError.malformedOutput("Missing status entry path.")
                }
                entries.append(GitStatusEntry(
                    kind: marker == "?" ? .untracked : .ignored,
                    path: String(decoding: path, as: UTF8.self),
                    originalPath: nil,
                    indexStatus: marker,
                    worktreeStatus: marker,
                    submoduleStatus: nil,
                    renameOrCopyScore: nil
                ))
            default:
                throw GitError.malformedOutput("Unknown status record.")
            }
        }
        let branch = GitBranchStatus(
            head: head,
            oid: oid,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            isUnborn: isUnborn,
            isDetached: isDetached
        )
        return GitStatus(branch: branch, entries: entries)
    }

    private static func trackedEntry(
        _ record: Data,
        kind: GitStatusEntry.Kind,
        fieldCount: Int,
        originalPath: String? = nil
    ) throws -> GitStatusEntry {
        let fields = record.split(separator: 0x20, maxSplits: fieldCount - 1, omittingEmptySubsequences: false)
        guard fields.count == fieldCount,
              fields[1].count == 2,
              let index = fields[1].first,
              let worktree = fields[1].last,
              let path = fields.last,
              !path.isEmpty else {
            throw GitError.malformedOutput("Invalid tracked file record.")
        }
        return GitStatusEntry(
            kind: kind,
            path: String(decoding: path, as: UTF8.self),
            originalPath: originalPath,
            indexStatus: Character(UnicodeScalar(index)),
            worktreeStatus: Character(UnicodeScalar(worktree)),
            submoduleStatus: String(decoding: fields[2], as: UTF8.self),
            renameOrCopyScore: kind == .renamedOrCopied ? String(decoding: fields[8], as: UTF8.self) : nil
        )
    }
}
