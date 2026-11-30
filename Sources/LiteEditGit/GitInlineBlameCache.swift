import Foundation
import LiteEditCore

/// Cache committed attribution for individual lines of a saved buffer. The
/// actor and the Git runner keep snapshot processing away from the UI thread.
package actor GitInlineBlameCache {
    private struct Key: Hashable {
        let fileURL: URL
        let documentID: DocumentID
        let savedRevision: Int
        let head: String
        let line: Int
    }

    private enum Entry {
        case attributed(GitBlameLine)
        case unattributed

        var line: GitBlameLine? {
            if case let .attributed(line) = self { return line }
            return nil
        }
    }

    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    package init() {}

    package func line(for document: Document, number: Int, in repository: GitRepository) async throws -> GitBlameLine? {
        guard number > 0, let url = document.fileURL, let path = repository.relativePath(for: url),
              let head = try await repository.blameHead() else { return nil }
        let key = Key(fileURL: url, documentID: document.id, savedRevision: document.savedRevision, head: head, line: number)
        if let entry = entries[key] { return entry.line }
        guard try await repository.isTrackedForBlame(path) else { return nil }
        let lines = try await repository.blame(path: path, contents: document.savedContent, line: number)
        // With --contents, Git reads its base revision from HEAD.
        guard try await repository.blameHead() == head else { return nil }
        try Task.checkCancellation()
        if let entry = entries[key] { return entry.line }
        let line = lines.first { $0.lineNumber == number && !$0.isUncommitted }
        if order.count == 256 { entries.removeValue(forKey: order.removeFirst()) }
        order.append(key)
        entries[key] = line.map(Entry.attributed) ?? .unattributed
        return line
    }

    /// Attribute dirty buffers only where the entire line lies in the common
    /// prefix or suffix. This also keeps later lines aligned after insertions.
    package nonisolated static func savedLine(in document: Document, range: NSRange, line: Int) -> Int? {
        guard range.length > 0 else { return nil }
        if !document.isModified { return line }
        let current = Array(document.content.utf16)
        let saved = Array(document.savedContent.utf16)
        let end = NSMaxRange(range)
        guard range.location >= 0, end <= current.count, !Task.isCancelled else { return nil }
        let prefixLine = end <= saved.count && current[..<end].elementsEqual(saved[..<end]) ? line : nil

        let start = saved.count - (current.count - range.location)
        guard start >= 0, start == 0 || saved[start - 1] == 0x0A,
              current[range.location...].elementsEqual(saved[start...]) else { return prefixLine }
        let suffixLine = saved[..<start].reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        if let prefixLine, prefixLine != suffixLine { return nil }
        return suffixLine
    }
}
