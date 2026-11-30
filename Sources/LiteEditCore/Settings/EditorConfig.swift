import Foundation

package struct EditorConfigSettings: Equatable, Sendable {
    package enum IndentStyle: String, Sendable { case tab, space }

    package enum EndOfLine: String, Sendable {
        case lf, crlf, cr

        package var text: String {
            switch self {
            case .lf: return "\n"
            case .crlf: return "\r\n"
            case .cr: return "\r"
            }
        }
    }

    package let indentStyle: IndentStyle?
    package let indentSize: Int?
    package let indentSizeUsesTabWidth: Bool
    package let tabWidth: Int?
    package let endOfLine: EndOfLine?
    package let trimTrailingWhitespace: Bool?
    package let insertFinalNewline: Bool?
    package let sourceFiles: [URL]

    fileprivate init(_ properties: [String: String], sourceFiles: [URL]) {
        func width(_ key: String) -> Int? {
            guard let value = properties[key].flatMap(Int.init), value > 0 else { return nil }
            return value
        }
        func boolean(_ key: String) -> Bool? {
            switch properties[key] {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        let explicitIndent = width("indent_size")
        indentStyle = properties["indent_style"].flatMap(IndentStyle.init(rawValue:))
        indentSizeUsesTabWidth = properties["indent_size"] == "tab"
        tabWidth = width("tab_width") ?? explicitIndent
        indentSize = explicitIndent ?? ((indentSizeUsesTabWidth || indentStyle == .tab) ? tabWidth : nil)
        endOfLine = properties["end_of_line"].flatMap(EndOfLine.init(rawValue:))
        trimTrailingWhitespace = boolean("trim_trailing_whitespace")
        insertFinalNewline = boolean("insert_final_newline")
        self.sourceFiles = sourceFiles
    }

    package var hasSavePolicy: Bool {
        endOfLine != nil || trimTrailingWhitespace == true || insertFinalNewline != nil
    }

    /// Apply only the policies explicitly set by the matching sections.
    package func applyingSavePolicy(to text: String) -> String {
        guard hasSavePolicy, !text.isEmpty else { return text }
        let bytes = Array(text.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        let prescribedEnding = endOfLine.map { Array($0.text.utf8) }
        var observedEnding: [UInt8]?
        var start = 0
        var index = 0
        let trim = trimTrailingWhitespace == true
        func appendLine(before end: Int) {
            var trimmed = end
            if trim {
                while trimmed > start, bytes[trimmed - 1] == 0x20 || (0x09...0x0C).contains(bytes[trimmed - 1]) {
                    trimmed -= 1
                }
                // Most source is ASCII. Consult Unicode whitespace only when
                // the line actually ends in a multibyte scalar.
                if trimmed > start, bytes[trimmed - 1] >= 0x80 {
                    let line = String(decoding: bytes[start..<trimmed], as: UTF8.self)
                    for scalar in line.unicodeScalars.reversed() {
                        guard CharacterSet.whitespaces.contains(scalar) else { break }
                        trimmed -= scalar.utf8.count
                    }
                }
            }
            result.append(contentsOf: bytes[start..<trimmed])
        }
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == 0x0A || byte == 0x0D else { index += 1; continue }
            appendLine(before: index)
            let next = index + (byte == 0x0D && index + 1 < bytes.count && bytes[index + 1] == 0x0A ? 2 : 1)
            if observedEnding == nil { observedEnding = Array(bytes[index..<next]) }
            if let prescribedEnding { result.append(contentsOf: prescribedEnding) }
            else { result.append(contentsOf: bytes[index..<next]) }
            index = next
            start = next
        }
        appendLine(before: bytes.count)
        if let insertFinalNewline {
            if insertFinalNewline {
                if let last = result.last, last != 0x0A, last != 0x0D {
                    result.append(contentsOf: prescribedEnding ?? observedEnding ?? [0x0A])
                }
            } else {
                while let last = result.last, last == 0x0A || last == 0x0D { result.removeLast() }
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
}

package final class EditorConfigResolver: @unchecked Sendable {
    package static let shared = EditorConfigResolver()

    private struct Signature: Equatable {
        let modified: Date?
        let size: UInt64?
        let inode: UInt64?

        init?(at url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            modified = attributes[.modificationDate] as? Date
            size = (attributes[.size] as? NSNumber)?.uint64Value
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    private struct Dependency {
        let url: URL
        let signature: Signature?
    }

    private struct Entry {
        let settings: EditorConfigSettings
        let dependencies: [Dependency]
    }

    private let lock = NSLock()
    private var cache: [URL: Entry] = [:]

    package init() {}

    package func settings(for file: URL) -> EditorConfigSettings {
        let file = file.standardizedFileURL
        return lock.withLock {
            if let cached = cache[file], cached.dependencies.allSatisfy({ $0.signature == Signature(at: $0.url) }) {
                return cached.settings
            }
            let entry = resolve(file)
            if cache.count >= 2048, let key = cache.keys.first { cache.removeValue(forKey: key) }
            cache[file] = entry
            return entry.settings
        }
    }

    package func invalidate(changedAt url: URL) {
        guard url.lastPathComponent == ".editorconfig" else { return }
        // FSEvents may report the canonical /private/var path while an editor
        // opened the same workspace through a symlink.
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        lock.withLock {
            cache = cache.filter { _, entry in
                !entry.dependencies.contains { $0.url.resolvingSymlinksInPath().standardizedFileURL == canonical }
            }
        }
    }

    private func resolve(_ file: URL) -> Entry {
        var configurations: [(url: URL, values: [String: String])] = []
        var dependencies: [Dependency] = []
        var directory = file.deletingLastPathComponent()
        while true {
            let url = directory.appendingPathComponent(".editorconfig")
            let signature = Signature(at: url)
            dependencies.append(.init(url: url, signature: signature))
            if signature != nil, let source = try? String(contentsOf: url, encoding: .utf8) {
                let relative = file.pathComponents.dropFirst(directory.pathComponents.count).joined(separator: "/")
                let configuration = Self.parse(source, relativePath: relative, filename: file.lastPathComponent)
                if !configuration.values.isEmpty { configurations.append((url, configuration.values)) }
                if configuration.root { break }
            }
            let parent = directory.deletingLastPathComponent()
            guard directory.path != "/", parent.path != directory.path else { break }
            directory = parent
        }

        var properties: [String: String] = [:]
        for configuration in configurations.reversed() {
            for (key, value) in configuration.values { properties[key] = value == "unset" ? nil : value }
        }
        return Entry(settings: .init(properties, sourceFiles: configurations.reversed().map(\.url)), dependencies: dependencies)
    }

    private static let recognized: Set<String> = [
        "indent_style", "indent_size", "tab_width", "end_of_line", "trim_trailing_whitespace", "insert_final_newline",
    ]

    private static func parse(_ source: String, relativePath: String, filename: String) -> (root: Bool, values: [String: String]) {
        var root = false
        var inSection = false
        var matches = false
        var values: [String: String] = [:]
        for raw in source.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            if line.first == "[", line.last == "]" {
                inSection = true
                let pattern = String(line.dropFirst().dropLast())
                matches = EditorConfigGlob.matches(pattern, path: relativePath, filename: filename)
            } else if let equals = line.firstIndex(of: "=") {
                let name = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces).lowercased()
                if !inSection, name == "root" { root = value == "true" }
                if matches, recognized.contains(name) { values[name] = value }
            }
        }
        return (root, values)
    }
}

private enum EditorConfigGlob {
    static func matches(_ pattern: String, path: String, filename: String) -> Bool {
        guard !pattern.isEmpty, pattern.prefix(1025).count <= 1024 else { return false }
        var insideClass = false
        let scoped = pattern.contains { character in
            if character == "[" { insideClass = true }
            if character == "]" { insideClass = false }
            return character == "/" && !insideClass
        }
        let literal = pattern.hasPrefix("/") ? String(pattern.dropFirst()) : pattern
        let target = scoped ? path : filename
        guard let regex = try? NSRegularExpression(pattern: "\\A" + expression(Array(literal), depth: 0) + "\\z") else { return false }
        return regex.firstMatch(in: target, range: NSRange(location: 0, length: target.utf16.count)) != nil
    }

    private static func expression(_ pattern: [Character], depth: Int) -> String {
        var index = 0
        var output = ""
        func escaped(_ character: Character) -> String { NSRegularExpression.escapedPattern(for: String(character)) }
        while index < pattern.count {
            let character = pattern[index]
            index += 1
            switch character {
            case "\\" where index < pattern.count:
                output += escaped(pattern[index])
                index += 1
            case "*" where index < pattern.count && pattern[index] == "*":
                index += 1
                if index < pattern.count, pattern[index] == "/" {
                    output += "(?:[\\s\\S]*/)?"
                    index += 1
                } else { output += "[\\s\\S]*" }
            case "*": output += "[^/]*"
            case "?": output += "[^/]"
            case "[":
                if let end = pattern[index...].firstIndex(of: "]"), end > index {
                    var characters = pattern[index..<end]
                    let negated = characters.first == "!"
                    if negated { characters = characters.dropFirst() }
                    if !characters.isEmpty {
                        let body = characters.indices.map { position in
                            let member = characters[position]
                            guard member == "-" else { return escaped(member) }
                            return position == characters.startIndex || position == characters.index(before: characters.endIndex)
                                ? "\\-" : "-"
                        }.joined()
                        output += "(?!/)[" + (negated ? "^" : "") + body + "]"
                        index = end + 1
                        continue
                    }
                }
                output += "\\["
            case "{" where depth < 8:
                if let group = alternatives(in: pattern, from: index) {
                    output += "(?:" + group.parts.map { expression($0, depth: depth + 1) }.joined(separator: "|") + ")"
                    index = group.end
                } else { output += "\\{" }
            default: output += escaped(character)
            }
        }
        return output
    }

    private static func alternatives(in pattern: [Character], from start: Int) -> (parts: [[Character]], end: Int)? {
        var parts: [[Character]] = []
        var cursor = start
        var begin = start
        var depth = 0
        while cursor < pattern.count {
            switch pattern[cursor] {
            case "\\": cursor += 1
            case "[":
                if let end = pattern[(cursor + 1)...].firstIndex(of: "]") { cursor = end }
            case "{": depth += 1
            case "}" where depth == 0:
                guard !parts.isEmpty else { return nil }
                parts.append(Array(pattern[begin..<cursor]))
                return (parts, cursor + 1)
            case "}": depth -= 1
            case "," where depth == 0:
                parts.append(Array(pattern[begin..<cursor]))
                begin = cursor + 1
            default: break
            }
            cursor += 1
        }
        return nil
    }
}
