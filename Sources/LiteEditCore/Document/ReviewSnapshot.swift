import Foundation

package struct ReviewSnapshot: Sendable {
    package static let byteLimit = 256 * 1024
    package let text: String
    package let firstLine: Int
    package let isExcerpt: Bool

    /// Reads UTF-8 source from a regular file. For large files, scan for the
    /// requested LF/CRLF/CR line in bounded chunks and retain only its context.
    package static func load(_ url: URL, targetLine: Int) throws -> Self {
        guard try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let limit = UInt64(byteLimit)
        if size <= limit {
            let bytes = try file.read(upToCount: byteLimit + 1) ?? Data()
            if bytes.count <= byteLimit {
                return Self(text: try decode(bytes), firstLine: 1, isExcerpt: false)
            }
            try file.seek(toOffset: 0)
        }

        let goal = max(0, targetLine)
        let radius = 24
        var starts: [UInt64] = [0]
        var offset: UInt64 = 0
        var line = 0
        var previousCR = false
        var start: UInt64?
        var firstLine = 0
        scan: while let bytes = try file.read(upToCount: 32 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            for byte in bytes {
                offset += 1
                if byte == 0x0A && previousCR {
                    if start == nil { starts[starts.count - 1] = offset }
                } else if byte == 0x0A || byte == 0x0D {
                    line += 1
                    if start == nil {
                        starts.append(offset)
                        if starts.count > radius + 1 { starts.removeFirst() }
                    }
                }
                previousCR = byte == 0x0D
                if start == nil, line >= goal, !previousCR {
                    let earliest = starts.last! - min(starts.last!, limit / 4)
                    let index = starts.firstIndex(where: { $0 >= earliest }) ?? (starts.count - 1)
                    start = starts[index]
                    firstLine = line - (starts.count - 1 - index)
                }
                if let start, offset - start >= limit || line - goal > radius {
                    break scan
                }
            }
        }
        try Task.checkCancellation()
        if start == nil {
            let last = starts.last!
            let earliest = last - min(last, limit / 4)
            let index = starts.firstIndex(where: { $0 >= earliest }) ?? (starts.count - 1)
            start = starts[index]
            firstLine = line - (starts.count - 1 - index)
        }
        let beginning = start ?? 0
        // Re-read precisely the retained window, excluding the scanner's lookahead.
        try file.seek(toOffset: beginning)
        let bytes = try file.read(upToCount: Int(min(limit, offset - beginning))) ?? Data()
        return Self(text: try decode(bytes, mayEndMidScalar: offset < size), firstLine: firstLine + 1, isExcerpt: true)
    }

    private static func decode(_ data: Data, mayEndMidScalar: Bool = false) throws -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if mayEndMidScalar {
            for count in 1...min(3, data.count) {
                if let text = String(data: data.dropLast(count), encoding: .utf8) { return text }
            }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }
}
