import Foundation
import LiteEditCore

public typealias GitDiffLineKind = DiffLineKind

public struct GitDiffLine: Sendable {
    public let kind: GitDiffLineKind
    public let text: String
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    fileprivate let bytes: Data

    fileprivate var presentation: DiffLine {
        DiffLine(kind: kind, text: text, oldLineNumber: oldLineNumber, newLineNumber: newLineNumber)
    }
}

public struct GitDiffHunk: Sendable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let heading: String?
    public let lines: [GitDiffLine]
    fileprivate let file: GitDiffFileHeader

    var presentation: DiffHunk {
        DiffHunk(oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount,
                 heading: heading, lines: lines.map(\.presentation))
    }

    public func patchData(forFilePath path: String, staged: Bool = false) throws -> Data {
        try validate(filePath: path)
        return try patchData(staged: staged)
    }

    /// Indices refer to `lines`, including context and end-of-file markers.
    public func patchData(forLineIndices indices: IndexSet, filePath: String, staged: Bool = false) throws -> Data {
        try validate(filePath: filePath)
        guard !indices.isEmpty, indices.allSatisfy({ lines.indices.contains($0) && lines[$0].isChange }) else {
            throw GitDiffError.invalidLineSelection
        }

        var selected: [(prefix: UInt8, bytes: Data, marker: Data?)] = []
        var oldLineCount = 0
        var newLineCount = 0
        for (index, line) in lines.enumerated() {
            let prefix: UInt8
            switch line.kind {
            case .context: prefix = 0x20
            case .deletion where indices.contains(index): prefix = 0x2D
            case .addition where indices.contains(index): prefix = 0x2B
            case .deletion where !staged, .addition where staged: prefix = 0x20
            default: continue
            }
            let next = index + 1
            let marker = lines.indices.contains(next) && lines[next].kind == .noNewline ? lines[next].bytes : nil
            selected.append((prefix, line.bytes.dropFirst(), marker))
            if prefix != 0x2B { oldLineCount += 1 }
            if prefix != 0x2D { newLineCount += 1 }
        }

        let lastOld = selected.lastIndex { $0.prefix != 0x2B }
        let lastNew = selected.lastIndex { $0.prefix != 0x2D }
        var header = file
        if oldLineCount > 0, header.oldPath == nil { header.oldPath = header.newPath }
        if newLineCount > 0, header.newPath == nil { header.newPath = header.oldPath }
        var body = Data()

        func append(_ prefix: UInt8, _ bytes: Data, marker: Data?) {
            body.append(prefix)
            body.append(bytes)
            body.append(0x0A)
            if let marker {
                body.append(marker)
                body.append(0x0A)
            }
        }

        for (index, line) in selected.enumerated() {
            let oldMarker = index == lastOld ? line.marker : nil
            let newMarker = index == lastNew ? line.marker : nil
            if line.prefix == 0x20, oldMarker != newMarker {
                // Keeping an unterminated line while adding another after it makes
                // that line interior on one side of the patch. Write its delimiter
                // explicitly, using the surrounding CRLF convention if present.
                let usesCRLF = selected[..<index].last(where: { $0.marker == nil })?.bytes.last == 0x0D ||
                    selected.dropFirst(index + 1).first(where: { $0.marker == nil })?.bytes.last == 0x0D
                var terminated = line.bytes
                if usesCRLF, terminated.last != 0x0D { terminated.append(0x0D) }
                append(0x2D, oldMarker == nil ? terminated : line.bytes, marker: oldMarker)
                append(0x2B, newMarker == nil ? terminated : line.bytes, marker: newMarker)
            } else {
                append(line.prefix, line.bytes, marker: oldMarker ?? newMarker)
            }
        }
        return try patchData(header: header, staged: staged, oldCount: oldLineCount, newCount: newLineCount, body: body)
    }

    private func validate(filePath path: String) throws {
        guard file.oldPath?.text == path || file.newPath?.text == path else {
            throw GitDiffError.filePathMismatch(path)
        }
    }

    fileprivate func patchData(staged: Bool) throws -> Data {
        guard lines.contains(where: \.isChange) else {
            throw GitDiffError.invalidHunk
        }

        // Keep the hunk's context so Git can verify the location of a pending change.
        var body = Data()
        for line in lines {
            body.append(line.bytes)
            body.append(0x0A)
        }
        return try patchData(header: file, staged: staged, oldCount: oldCount, newCount: newCount, body: body)
    }

    private func patchData(
        header: GitDiffFileHeader, staged: Bool, oldCount: Int, newCount: Int, body: Data
    ) throws -> Data {
        // The side that is already in the index supplies the insertion boundary for both ranges.
        let indexStart = staged ? newStart : oldStart
        let indexCount = staged ? self.newCount : self.oldCount
        let boundary = indexStart - (indexCount == 0 ? 0 : 1)
        let oldRange = Self.range(at: boundary, count: oldCount)
        let newRange = Self.range(at: boundary, count: newCount)
        var patch = try header.patchHeader(staged: staged)
        patch.append(contentsOf: "@@ -\(oldRange) +\(newRange) @@\n".utf8)
        patch.append(body)
        return patch
    }

    private static func range(at boundary: Int, count: Int) -> String {
        let start = boundary + (count == 0 ? 0 : 1)
        return count == 1 ? String(start) : "\(start),\(count)"
    }
}

public struct GitFileDiff: Sendable {
    public let oldPath: String?
    public let newPath: String?
    public let hunks: [GitDiffHunk]
    public let isBinary: Bool

    package var presentation: FileDiff {
        FileDiff(oldPath: oldPath, newPath: newPath, hunks: hunks.map(\.presentation), isBinary: isBinary)
    }

    public func patchData(forHunkAt index: Int, staged: Bool = false) throws -> Data {
        guard hunks.indices.contains(index) else { throw GitDiffError.invalidHunk }
        return try hunks[index].patchData(staged: staged)
    }

    public func patch(forHunkAt index: Int, staged: Bool = false) throws -> String {
        String(decoding: try patchData(forHunkAt: index, staged: staged), as: UTF8.self)
    }
}

public enum GitDiffError: LocalizedError {
    case malformedHunk(String)
    case invalidHunk
    case invalidLineSelection
    case missingFilePath
    case filePathMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .malformedHunk(let header): return "Invalid Git diff hunk: \(header)"
        case .invalidHunk: return "The selected Git diff hunk is unavailable."
        case .invalidLineSelection: return "Select one or more added or deleted lines from this hunk."
        case .missingFilePath: return "The Git diff is missing its file path."
        case .filePathMismatch(let path): return "The Git diff hunk does not belong to \(path)."
        }
    }
}

public enum GitDiff {
    public static func parse(_ text: String) throws -> [GitFileDiff] {
        try parse(Data(text.utf8))
    }

    public static func parse(_ data: Data) throws -> [GitFileDiff] {
        // A Swift Character can contain CRLF as one grapheme. Split the bytes at LF
        // so that a CR from the original file is retained in the patch.
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var files: [GitFileDiff] = []
        var file: GitDiffFileHeader?
        var hunks: [GitDiffHunk] = []
        var cursor = 0
        while cursor < lines.count {
            let line = lines[cursor]
            cursor += 1
            if line.starts(with: "diff --git ".utf8) {
                if let file { files.append(file.diff(hunks: hunks)) }
                file = GitDiffFileHeader(line.dropFirst("diff --git ".utf8.count))
                hunks.removeAll(keepingCapacity: true)
                continue
            }
            guard file != nil else { continue }
            if line.starts(with: "@@ ".utf8), let header = file {
                let hunk = try parseHunk(line, body: lines, cursor: &cursor, file: header)
                hunks.append(hunk)
            } else {
                file?.readMetadata(line)
            }
        }
        if let file { files.append(file.diff(hunks: hunks)) }
        return files
    }

    private static func parseHunk(
        _ header: Data, body: [Data], cursor: inout Int, file: GitDiffFileHeader
    ) throws -> GitDiffHunk {
        let text = String(decoding: header, as: UTF8.self)
        let coordinates = text.dropFirst(3)
        guard let close = coordinates.range(of: " @@") else { throw GitDiffError.malformedHunk(text) }
        let ranges = coordinates[..<close.lowerBound].split(separator: " ")
        guard ranges.count == 2,
              let old = parseRange(ranges[0], sign: "-"),
              let new = parseRange(ranges[1], sign: "+") else {
            throw GitDiffError.malformedHunk(text)
        }
        let label = coordinates[close.upperBound...]
        let heading = label.first == " " ? label.dropFirst() : label
        var oldRead = 0
        var newRead = 0
        var result: [GitDiffLine] = []
        while cursor < body.count {
            let line = body[cursor]
            if line.starts(with: "\\ ".utf8), let previous = result.last, previous.kind != .noNewline {
                result.append(GitDiffLine(kind: .noNewline, text: String(decoding: line.dropFirst(2), as: UTF8.self),
                                          oldLineNumber: nil, newLineNumber: nil, bytes: line))
                cursor += 1
                continue
            }
            if oldRead == old.count && newRead == new.count { break }

            let kind: GitDiffLineKind
            let oldLine: Int?
            let newLine: Int?
            switch line.first {
            case 0x20, nil: // Git can omit the context prefix on empty lines.
                kind = .context
                oldLine = old.start + oldRead
                newLine = new.start + newRead
                oldRead += 1
                newRead += 1
            case 0x2B:
                kind = .addition
                oldLine = nil
                newLine = new.start + newRead
                newRead += 1
            case 0x2D:
                kind = .deletion
                oldLine = old.start + oldRead
                newLine = nil
                oldRead += 1
            default:
                throw GitDiffError.malformedHunk(text)
            }
            guard oldRead <= old.count && newRead <= new.count else { throw GitDiffError.malformedHunk(text) }
            let payload = line.dropFirst()
            let visible = payload.last == 0x0D ? payload.dropLast() : payload
            let bytes = line.isEmpty ? Data([0x20]) : line
            result.append(GitDiffLine(kind: kind, text: String(decoding: visible, as: UTF8.self),
                                      oldLineNumber: oldLine, newLineNumber: newLine, bytes: bytes))
            cursor += 1
        }
        guard oldRead == old.count && newRead == new.count else { throw GitDiffError.malformedHunk(text) }
        return GitDiffHunk(oldStart: old.start, oldCount: old.count, newStart: new.start, newCount: new.count,
                           heading: heading.isEmpty ? nil : String(heading), lines: result, file: file)
    }

    private static func parseRange(_ text: Substring, sign: Character) -> (start: Int, count: Int)? {
        guard text.first == sign else { return nil }
        let fields = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let start = Int(fields[0]), start >= 0,
              let count = fields.count == 2 ? Int(fields[1]) : 1,
              count >= 0, count < Int.max - start, count == 0 || start > 0 else { return nil }
        return (start, count)
    }
}

private extension GitDiffLine {
    var isChange: Bool { kind == .addition || kind == .deletion }
}

private struct GitDiffFileHeader: Sendable {
    var oldPath: GitDiffPath?
    var newPath: GitDiffPath?
    var oldMode: String?
    var newMode: String?
    var isBinary = false

    init(_ paths: Data) {
        let fields = GitDiffPath.splitHeader(paths)
        oldPath = GitDiffPath(fields.old, prefix: "a/")
        newPath = GitDiffPath(fields.new, prefix: "b/")
    }

    mutating func readMetadata(_ line: Data) {
        func value(after prefix: String) -> Data? {
            line.starts(with: prefix.utf8) ? line.dropFirst(prefix.utf8.count) : nil
        }
        if let old = value(after: "--- ") {
            oldPath = GitDiffPath(old, prefix: "a/")
        } else if let new = value(after: "+++ ") {
            newPath = GitDiffPath(new, prefix: "b/")
        } else if let old = value(after: "rename from ") ?? value(after: "copy from ") {
            oldPath = GitDiffPath(old)
        } else if let new = value(after: "rename to ") ?? value(after: "copy to ") {
            newPath = GitDiffPath(new)
        } else if let mode = value(after: "new file mode ") {
            oldPath = nil
            newMode = String(decoding: mode, as: UTF8.self)
        } else if let mode = value(after: "deleted file mode ") {
            newPath = nil
            oldMode = String(decoding: mode, as: UTF8.self)
        } else if line.starts(with: "Binary files ".utf8) || line.starts(with: "GIT binary patch".utf8) {
            isBinary = true
        }
    }

    func diff(hunks: [GitDiffHunk]) -> GitFileDiff {
        GitFileDiff(oldPath: oldPath?.text, newPath: newPath?.text, hunks: hunks, isBinary: isBinary)
    }

    func patchHeader(staged: Bool) throws -> Data {
        // With a rename or copy already in the index, reverse only the content changes.
        guard let path = (staged ? newPath ?? oldPath : oldPath ?? newPath) else {
            throw GitDiffError.missingFilePath
        }
        let oldToken = path.patchToken(prefix: "a/")
        let newToken = path.patchToken(prefix: "b/")
        var header = "diff --git \(oldToken) \(newToken)\n"
        if oldPath == nil {
            header += "new file mode \(newMode ?? "100644")\n"
        } else if newPath == nil {
            header += "deleted file mode \(oldMode ?? "100644")\n"
        }
        header += "--- \(oldPath == nil ? "/dev/null" : oldToken)\n"
        header += "+++ \(newPath == nil ? "/dev/null" : newToken)\n"
        return Data(header.utf8)
    }
}

private struct GitDiffPath: Sendable {
    let bytes: Data
    var text: String { String(decoding: bytes, as: UTF8.self) }

    init?(_ token: Data?, prefix: String = "") {
        guard var token, !token.isEmpty else { return nil }
        if token.last == 0x09 { token = token.dropLast() }
        token = Self.unquote(token)
        guard token != Data("/dev/null".utf8) else { return nil }
        bytes = token.starts(with: prefix.utf8) ? token.dropFirst(prefix.utf8.count) : token
    }

    func patchToken(prefix: String) -> String {
        let path = Data(prefix.utf8) + bytes
        if path.allSatisfy({ (0x21...0x7E).contains($0) && $0 != 0x22 && $0 != 0x5C }) {
            return String(decoding: path, as: UTF8.self)
        }
        var result = "\""
        for byte in path {
            switch byte {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x20...0x7E: result.append(Character(UnicodeScalar(byte)))
            default: result += String(format: "\\%03o", Int(byte))
            }
        }
        return result + "\""
    }

    static func splitHeader(_ paths: Data) -> (old: Data?, new: Data?) {
        if paths.first == 0x22 {
            var escaped = false
            for index in paths.indices.dropFirst() {
                let byte = paths[index]
                if byte == 0x22 && !escaped {
                    return (paths[...index], paths[paths.index(after: index)...].dropFirst())
                }
                escaped = byte == 0x5C && !escaped
            }
            return (nil, nil)
        }
        if let split = paths.range(of: Data(" \"b/".utf8)) {
            return (paths[..<split.lowerBound], paths[paths.index(after: split.lowerBound)...])
        }
        // Git leaves spaces unquoted here. For an unchanged pathname, find the split
        // whose relative names agree. The rename metadata supplies authoritative paths.
        let separator = Data(" b/".utf8)
        var searchStart = paths.startIndex
        var fallback: (Data?, Data?) = (nil, nil)
        while let split = paths.range(of: separator, in: searchStart..<paths.endIndex) {
            let old = paths[..<split.lowerBound]
            let new = paths[paths.index(after: split.lowerBound)...]
            if old.dropFirst(2) == new.dropFirst(2) { return (old, new) }
            if fallback.0 == nil { fallback = (old, new) }
            searchStart = split.upperBound
        }
        return fallback
    }

    private static func unquote(_ token: Data) -> Data {
        guard token.first == 0x22, token.last == 0x22, token.count >= 2 else { return token }
        let bytes = Array(token.dropFirst().dropLast())
        var cursor = 0
        var result = Data()
        while cursor < bytes.count {
            let byte = bytes[cursor]
            cursor += 1
            guard byte == 0x5C, cursor < bytes.count else {
                result.append(byte)
                continue
            }
            let escaped = bytes[cursor]
            cursor += 1
            switch escaped {
            case 0x30...0x37:
                var value = Int(escaped - 0x30)
                for _ in 0..<2 where cursor < bytes.count && (0x30...0x37).contains(bytes[cursor]) {
                    value = value * 8 + Int(bytes[cursor] - 0x30)
                    cursor += 1
                }
                result.append(UInt8(truncatingIfNeeded: value))
            case 0x61: result.append(0x07)
            case 0x62: result.append(0x08)
            case 0x74: result.append(0x09)
            case 0x6E: result.append(0x0A)
            case 0x76: result.append(0x0B)
            case 0x66: result.append(0x0C)
            case 0x72: result.append(0x0D)
            default: result.append(escaped)
            }
        }
        return result
    }
}
