import Foundation

package struct WorkspaceSearchFileResult: Equatable, Sendable {
    package let fileURL: URL
    package let relativePath: String
    package let matches: [WorkspaceSearchLineMatch]
}

package struct WorkspaceSearchLineMatch: Equatable, Sendable {
    /// One-based line number in the file.
    package let lineNumber: Int
    package let preview: String
    /// UTF-16 offsets within the preview.
    package let ranges: [NSRange]

    package init(lineNumber: Int, preview: String, ranges: [NSRange]) {
        self.lineNumber = lineNumber
        self.preview = preview
        self.ranges = ranges
    }
}

package struct WorkspaceSearchService: Sendable {
    package init() {}

    package func search(
        root: URL, query: String, caseSensitive: Bool = false, useRegex: Bool = false, wholeWord: Bool = false
    ) async throws -> [WorkspaceSearchFileResult] {
        try Task.checkCancellation()
        guard !query.isEmpty else { return [] }

        return try await Self.scan {
            let pattern = try SearchPattern(query: query, caseSensitive: caseSensitive, useRegex: useRegex,
                                            wholeWord: wholeWord)
            return try Self.walk(root) { url, path in
                guard let data = try Self.readTextData(url), let text = String(data: data, encoding: .utf8) else {
                    return nil
                }
                let matches = try Self.matchingLines(in: text) { preview, _, lineNumber in
                    let ranges = try pattern.ranges(in: preview)
                    return ranges.isEmpty ? nil : WorkspaceSearchLineMatch(lineNumber: lineNumber, preview: preview, ranges: ranges)
                }
                return matches.isEmpty ? nil : WorkspaceSearchFileResult(fileURL: url, relativePath: path, matches: matches)
            }
        }
    }

    static func scan<Result: Sendable>(_ operation: @escaping @Sendable () throws -> Result) async throws -> Result {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            let results = try await worker.value
            try Task.checkCancellation()
            return results
        } onCancel: {
            worker.cancel()
        }
    }

    private struct Directory {
        let url: URL
        let relativePrefix: String
        let inheritedRules: [GitignoreRule]
    }

    static func walk<Result>(_ root: URL, visit: (URL, String) throws -> Result?) throws -> [Result] {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var pending = [Directory(url: root.standardizedFileURL, relativePrefix: "", inheritedRules: [])]
        var results: [(String, Result)] = []

        while let directory = pending.popLast() {
            try Task.checkCancellation()
            let entries: [URL]
            do {
                entries = try fileManager.contentsOfDirectory(
                    at: directory.url, includingPropertiesForKeys: Array(keys)
                )
            } catch {
                if directory.relativePrefix.isEmpty { throw error }
                continue
            }
            let rules = directory.inheritedRules + GitignoreRule.read(
                from: directory.url, prefix: directory.relativePrefix
            )

            for url in entries {
                try Task.checkCancellation()
                let name = url.lastPathComponent
                guard !WorkspaceService.excludedNames.contains(name),
                      let properties = try? url.resourceValues(forKeys: keys),
                      properties.isSymbolicLink == false else { continue }

                let path = directory.relativePrefix + name
                let isDirectory = properties.isDirectory == true
                // Git cannot re-include descendants of a directory that remains ignored.
                if let rule = rules.last(where: { $0.matches(path: path, name: name, isDirectory: isDirectory) }),
                   rule.excludes { continue }

                if isDirectory {
                    pending.append(Directory(url: url, relativePrefix: path + "/", inheritedRules: rules))
                } else if properties.isRegularFile == true, let result = try visit(url, path) {
                    results.append((path, result))
                }
            }
        }
        return results.sorted { $0.0 < $1.0 }.map(\.1)
    }

    static func readTextData(_ url: URL) throws -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Stop as soon as a NUL marks binary content, and check cancellation between reads.
        var data = Data()
        while true {
            try Task.checkCancellation()
            do {
                guard let block = try handle.read(upToCount: 128 * 1024), !block.isEmpty else { break }
                guard !block.contains(0) else { return nil }
                data.append(block)
            } catch {
                return nil
            }
        }
        return data
    }

    static func matchingLines<Result>(
        in content: String, visit: (String, NSRange, Int) throws -> Result?
    ) throws -> [Result] {
        let text = content as NSString
        var cursor = 0
        var contentEnd = 0
        var lineNumber = 1
        var matches: [Result] = []

        // Use the same line boundaries as TextCoordinateMap, including the trailing empty line.
        repeat {
            try Task.checkCancellation()
            var next = cursor
            contentEnd = cursor
            if cursor < text.length {
                text.getLineStart(nil, end: &next, contentsEnd: &contentEnd,
                                  for: NSRange(location: cursor, length: 0))
            }
            let range = NSRange(location: cursor, length: contentEnd - cursor)
            if let match = try visit(text.substring(with: range), range, lineNumber) {
                matches.append(match)
            }
            cursor = next
            lineNumber += 1
        } while contentEnd < text.length

        return matches
    }
}

enum SearchPattern {
    case literal(String, NSString.CompareOptions)
    case regex(NSRegularExpression)

    init(query: String, caseSensitive: Bool, useRegex: Bool, wholeWord: Bool) throws {
        if useRegex || wholeWord {
            let pattern = useRegex ? query : NSRegularExpression.escapedPattern(for: query)
            let bounded = wholeWord ? "(?<!\\w)(?:\(pattern))(?!\\w)" : pattern
            self = .regex(try NSRegularExpression(pattern: bounded, options: caseSensitive ? [] : .caseInsensitive))
        } else {
            self = .literal(query, caseSensitive ? [] : .caseInsensitive)
        }
    }

    var captureCount: Int {
        if case let .regex(expression) = self { return expression.numberOfCaptureGroups }
        return 0
    }

    func ranges(in line: String) throws -> [NSRange] {
        var ranges: [NSRange] = []
        try forEachMatch(in: line) { range, _ in ranges.append(range) }
        return ranges
    }

    func forEachMatch(in line: String, _ visit: (NSRange, NSTextCheckingResult?) -> Void) throws {
        let length = line.utf16.count
        switch self {
        case let .literal(query, options):
            let text = line as NSString
            var cursor = 0
            while cursor < length {
                try Task.checkCancellation()
                let remaining = NSRange(location: cursor, length: length - cursor)
                let match = text.range(of: query, options: options, range: remaining)
                guard match.location != NSNotFound, match.length > 0 else { break }
                visit(match, nil)
                cursor = NSMaxRange(match)
            }
        case let .regex(expression):
            expression.enumerateMatches(in: line, options: .reportProgress, range: NSRange(location: 0, length: length)) {
                result, _, stop in
                if Task.isCancelled {
                    stop.pointee = true
                } else if let result {
                    visit(result.range, result)
                }
            }
            try Task.checkCancellation()
        }
    }
}

private struct GitignoreRule {
    let prefix: String
    let directoryOnly: Bool
    let pathPattern: Bool
    let excludes: Bool
    let expression: NSRegularExpression

    static func read(from directory: URL, prefix: String) -> [Self] {
        let url = directory.appendingPathComponent(".gitignore")
        guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              properties.isRegularFile == true, properties.isSymbolicLink == false,
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return contents.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).compactMap {
            Self(line: $0, prefix: prefix)
        }
    }

    init?(line: Substring, prefix: String) {
        var pattern = line
        while pattern.last == " " {
            let escapes = pattern.dropLast().reversed().prefix(while: { $0 == "\\" }).count
            if escapes % 2 == 1 { break }
            pattern.removeLast()
        }
        guard !pattern.isEmpty, pattern.first != "#" else { return nil }
        excludes = pattern.first != "!"
        if !excludes { pattern.removeFirst() }
        directoryOnly = pattern.last == "/"
        if directoryOnly { pattern.removeLast() }
        pathPattern = pattern.contains("/")
        if pattern.first == "/" { pattern.removeFirst() }

        guard !pattern.isEmpty,
              let glob = Self.regex(forGlob: Array(pattern)),
              let expression = try? NSRegularExpression(pattern: "\\A" + glob + "\\z") else { return nil }
        self.prefix = prefix
        self.expression = expression
    }

    func matches(path: String, name: String, isDirectory: Bool) -> Bool {
        guard !directoryOnly || isDirectory else { return false }
        // The walker applies only rules inherited from this path's ancestors.
        let candidate = pathPattern ? String(path.dropFirst(prefix.count)) : name
        return expression.firstMatch(in: candidate, range: NSRange(location: 0, length: candidate.utf16.count)) != nil
    }

    private static func regex(forGlob glob: [Character]) -> String? {
        var pattern = ""
        var index = 0
        while index < glob.count {
            let character = glob[index]
            switch character {
            case "\\":
                index += 1
                guard index < glob.count else { return nil }
                pattern += NSRegularExpression.escapedPattern(for: String(glob[index]))
            case "*":
                let start = index
                while index + 1 < glob.count && glob[index + 1] == "*" { index += 1 }
                let endsComponent = index + 1 == glob.count || glob[index + 1] == "/"
                if index == start + 1, endsComponent, start == 0 || glob[start - 1] == "/" {
                    if index + 1 == glob.count {
                        pattern += #"[\s\S]*"#
                    } else {
                        index += 1
                        pattern += "(?:[^/]+/)*"
                    }
                } else {
                    pattern += "[^/]*"
                }
            case "?":
                pattern += "[^/]"
            case "[":
                guard let (characterClass, end) = regexCharacterClass(in: glob, from: index + 1) else { return nil }
                pattern += characterClass
                index = end
            default:
                pattern += NSRegularExpression.escapedPattern(for: String(character))
            }
            index += 1
        }
        return pattern
    }

    private static func regexCharacterClass(in glob: [Character], from start: Int) -> (String, Int)? {
        var index = start
        var pattern = "(?!/)["
        if index < glob.count && (glob[index] == "!" || glob[index] == "^") {
            pattern += "^"
            index += 1
        }
        if index < glob.count && glob[index] == "]" {
            pattern += #"\]"#
            index += 1
        }
        while index < glob.count {
            let character = glob[index]
            switch character {
            case "]":
                return (pattern + "]", index)
            case "\\":
                index += 1
                guard index < glob.count else { return nil }
                let escaped = String(glob[index])
                if escaped == "-" || escaped == "&" {
                    pattern += "\\" + escaped
                } else {
                    pattern += NSRegularExpression.escapedPattern(for: escaped)
                }
            case "-":
                pattern += "-"
            case "&":
                pattern += #"\&"#
            default:
                pattern += NSRegularExpression.escapedPattern(for: String(character))
            }
            index += 1
        }
        return nil
    }
}
