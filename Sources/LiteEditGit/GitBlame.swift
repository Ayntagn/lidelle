import Foundation

public struct GitBlameLine: Equatable, Sendable {
    public let commitHash: String
    public let author: String
    public let timestamp: Date?
    public let summary: String
    public let lineNumber: Int

    public var shortHash: String { String(commitHash.prefix(8)) }
    public var isUncommitted: Bool { commitHash.allSatisfy { $0 == "0" } }
}

public enum GitBlame {
    public static func parse(_ data: Data) throws -> [GitBlameLine] {
        var result: [GitBlameLine] = []
        var header: (hash: String, line: Int)?
        var author: String?
        var timestamp: Date?
        var summary: String?

        // Porcelain prefixes source lines with a tab; LF bytes delimit records even
        // for files whose source lines end in CRLF.
        for bytes in data.split(separator: 0x0A) {
            if bytes.first == 0x09 {
                guard let record = header, let author, let summary else {
                    throw GitError.malformedOutput("Incomplete blame record.")
                }
                let date = record.hash.allSatisfy { $0 == "0" } ? nil : timestamp
                result.append(GitBlameLine(commitHash: record.hash, author: author, timestamp: date,
                                           summary: summary, lineNumber: record.line))
                header = nil
                continue
            }
            let text = String(decoding: bytes, as: UTF8.self)
            if let space = text.firstIndex(of: " ") {
                let key = text[..<space]
                let value = text[text.index(after: space)...]
                switch key {
                case "author": author = String(value)
                case "author-time": timestamp = Int64(value).map { Date(timeIntervalSince1970: TimeInterval($0)) }
                case "summary": summary = String(value)
                default:
                    guard GitHistory.isHex(String(key)), key.utf8.count == 40 || key.utf8.count == 64 else { continue }
                    let coordinates = value.split(separator: " ")
                    guard header == nil, (2...3).contains(coordinates.count),
                          let number = Int(coordinates[1]), number > 0 else {
                        throw GitError.malformedOutput("Invalid line number in blame record.")
                    }
                    header = (String(key), number)
                    author = nil
                    timestamp = nil
                    summary = nil
                }
            }
        }
        guard header == nil else { throw GitError.malformedOutput("Incomplete blame record.") }
        return result
    }
}
