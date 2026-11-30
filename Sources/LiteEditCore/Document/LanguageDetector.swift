import Foundation

package enum LanguageDetectionSource: String, Sendable {
    case manual, filename, `extension`, modeline, shebang, content, fallback
}

package struct LanguageDetection: Equatable, Sendable {
    package let language: DocumentLanguage
    package let source: LanguageDetectionSource

    static let fallback = LanguageDetection(language: .plainText, source: .fallback)
}

package enum LanguageDetector {
    package static let sampleByteLimit = 4096

    package static func detect(
        fileURL: URL? = nil, content: String = "", manual: DocumentLanguage? = nil
    ) -> LanguageDetection {
        if let manual { return .init(language: manual, source: .manual) }
        if let fileURL {
            let filename = fileURL.lastPathComponent.lowercased()
            if let language = filenames[filename] { return .init(language: language, source: .filename) }
            if filename.hasPrefix("dockerfile.") || filename.hasPrefix("containerfile.") {
                return .init(language: .dockerfile, source: .filename)
            }
            if let language = DocumentLanguage.forExtension(fileURL.pathExtension) { return .init(language: language, source: .extension) }
        }
        return detectText(content, stream: false, complete: true, inferContent: fileURL?.pathExtension.isEmpty ?? true)
    }

    static func detectStream(_ content: String, complete: Bool) -> LanguageDetection {
        detectText(content, stream: true, complete: complete, inferContent: true)
    }

    private static let filenames: [String: DocumentLanguage] = [
        "makefile": .makefile, "gnumakefile": .makefile, "bsdmakefile": .makefile,
        "dockerfile": .dockerfile, "containerfile": .dockerfile,
        "cmakelists.txt": .cmake, "justfile": .just, ".justfile": .just,
        "brewfile": .ruby, "podfile": .ruby, "gemfile": .ruby, "rakefile": .ruby, "vagrantfile": .ruby,
        "nginx.conf": .nginx, "nginx.conf.default": .nginx, "mime.types": .nginx,
        ".gitignore": .ini, ".gitattributes": .ini, ".gitconfig": .ini, ".editorconfig": .ini,
        ".bashrc": .shell, ".bash_profile": .shell, ".bash_login": .shell, ".profile": .shell,
        ".zshrc": .shell, ".zprofile": .shell, ".zshenv": .shell, ".zlogin": .shell,
        ".env": .shell, ".npmrc": .ini,
    ]

    private static let aliases: [String: DocumentLanguage] = [
        "text": .plainText, "plaintext": .plainText, "fundamental": .plainText,
        "shell-script": .shell, "shellsession": .shell, "console": .shell,
        "js2": .javascript, "node": .javascript, "golang": .go, "py3": .python, "python3": .python,
        "objc": .objectiveC, "obj-c": .objectiveC, "objectivec": .objectiveC, "objcpp": .objectiveC,
        "objective-c++": .objectiveC, "c#": .csharp, "c-sharp": .csharp, "make": .makefile,
        "docker": .dockerfile, "terraform": .hcl, "proto3": .protobuf, "postgresql": .sql,
    ]

    package static func language(forAlias name: String) -> DocumentLanguage? {
        let id = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return aliases[id] ?? DocumentLanguage(rawValue: id) ?? DocumentLanguage.forExtension(id)
    }

    private static let emacs = try! NSRegularExpression(pattern: #"-\*-\s*(.*?)\s*-\*-"#)
    private static let emacsMode = try! NSRegularExpression(pattern: #"(?:^|;)\s*mode\s*:\s*([A-Za-z][A-Za-z0-9_+.-]*)\s*(?=;|$)"#, options: .caseInsensitive)
    private static let vim = try! NSRegularExpression(pattern: #"(?:^|\s)(?:vi|vim|ex):([^\r\n]*)"#, options: .caseInsensitive)
    private static let vimMode = try! NSRegularExpression(pattern: #"(?:^|[\s:])(?:ft|filetype|syntax)=([A-Za-z][A-Za-z0-9_+.-]*)(?=$|[\s:])"#, options: .caseInsensitive)
    private static let python = try! NSRegularExpression(pattern: #"\A(?:python|pypy)(?:[23](?:\.[0-9]+)*)?\z"#)
    private static let shellHeader = try! NSRegularExpression(pattern: #"\A(?:if[\t ]+.+(?:;[\t ]*then|[\t ]*\r?\n[\t ]*then)\b|(?:for|while|until)[\t ]+.+(?:;[\t ]*do|[\t ]*\r?\n[\t ]*do)\b|set[\t ]+-(?:[a-z]*[eu][a-z]*)(?:\s|$))"#)
    private static let goHeader = try! NSRegularExpression(pattern: #"\Apackage[\t ]+[a-zA-Z_][a-zA-Z0-9_]*[\t ]*(?://[^\r\n]*)?(?:\r\n|\n|\r)"#)
    private static let goBody = try! NSRegularExpression(pattern: #"(?m)^[\t ]*(?:func[\t ]+[a-zA-Z_][a-zA-Z0-9_]*[\t ]*\(|import[\t ]*[\"(])"#)
    private static let htmlDoctype = try! NSRegularExpression(pattern: #"\A<!doctype\s+html(?:\s|>)"#, options: .caseInsensitive)
    private static let xmlHeader = try! NSRegularExpression(pattern: #"\A(?:<\?xml\s+version\s*=|<!DOCTYPE\s+[A-Za-z_])"#)

    private static func detectText(_ content: String, stream: Bool, complete: Bool, inferContent: Bool) -> LanguageDetection {
        guard !content.isEmpty else { return .fallback }
        let utf8 = content.utf8
        let prefix = utf8.prefix(sampleByteLimit)
        var sample = String(decoding: prefix, as: UTF8.self)
        if sample.hasPrefix("\u{FEFF}") { sample.removeFirst() }
        let clipped = prefix.endIndex != utf8.endIndex
        var lines = sample.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true || clipped || !complete { lines = Array(lines.dropLast()) }
        if let language = lines.prefix(5).compactMap(modeline).first {
            return .init(language: language, source: .modeline)
        }
        if !stream, lines.count > 5 || clipped {
            let suffix = utf8.suffix(sampleByteLimit)
            let tail = String(decoding: suffix, as: UTF8.self)
            var tailLines = tail.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if tailLines.last?.isEmpty == true { tailLines.removeLast() }
            if suffix.startIndex != utf8.startIndex { tailLines = Array(tailLines.dropFirst()) }
            if let language = tailLines.suffix(5).compactMap(modeline).first {
                return .init(language: language, source: .modeline)
            }
        }
        if let line = lines.first, let language = shebang(line) {
            return .init(language: language, source: .shebang)
        }
        if inferContent, let language = infer(from: sample, clipped: clipped) {
            return .init(language: language, source: .content)
        }
        return .fallback
    }

    private static func modeline(_ line: Substring) -> DocumentLanguage? {
        guard line.utf8.prefix(513).count <= 512 else { return nil }
        let line = String(line)
        if let block = capture(emacs, in: line),
           let detected = language(forAlias: capture(emacsMode, in: block) ?? block) { return detected }
        if let block = capture(vim, in: line), let mode = capture(vimMode, in: block) { return language(forAlias: mode) }
        return nil
    }

    private static func capture(_ regex: NSRegularExpression, in text: String) -> String? {
        guard let match = regex.firstMatch(in: text, range: whole(text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func shebang(_ line: Substring) -> DocumentLanguage? {
        guard line.hasPrefix("#!"), line.utf8.prefix(1025).count <= 1024,
              let words = shellWords(line.dropFirst(2)), let executable = words.first else { return nil }
        let first = basename(executable)
        if first != "env" { return interpreter(first) }
        var index = 1
        while index < words.count {
            let word = words[index]
            if word == "--" { return index + 1 < words.count ? interpreter(basename(words[index + 1])) : nil }
            if word == "-S" || word == "--split-string" {
                index += 1
                continue
            }
            if word.hasPrefix("--split-string="), let command = shellWords(word.dropFirst("--split-string=".count))?.first {
                return interpreter(basename(command))
            }
            if word == "-u" || word == "--unset" || word == "-C" || word == "--chdir" {
                index += 2
                continue
            }
            if ["-i", "--ignore-environment", "-v", "--debug", "-"].contains(word)
                || word.hasPrefix("--unset=") || word.hasPrefix("--chdir=") || isAssignment(word) {
                index += 1
                continue
            }
            return interpreter(basename(word))
        }
        return nil
    }

    private static func basename(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[..<equals].utf8
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 }
        guard let first = name.first, letter(first) else { return false }
        return name.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
    }

    private static func interpreter(_ name: String) -> DocumentLanguage? {
        switch name {
        case "sh", "bash", "dash", "zsh", "ksh", "fish", "ash": return .shell
        case "node", "nodejs", "bun", "deno": return .javascript
        case "tsx", "ts-node": return .typescript
        case "ruby", "jruby": return .ruby
        case "lua", "luajit", "lua5.1", "lua5.2", "lua5.3", "lua5.4": return .lua
        case "kotlin", "kotlinc": return .kotlin
        case "csx", "csi": return .csharp
        case "swift": return .swift
        default: return matches(python, name) ? .python : nil
        }
    }

    private static func shellWords(_ input: Substring) -> [String]? {
        var quote: Character?
        var escaped = false
        var current = ""
        var started = false
        var words: [String] = []
        for character in input {
            if escaped { current.append(character); escaped = false }
            else if character == "\\", quote != "'" { escaped = true; started = true }
            else if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" { quote = character; started = true }
            else if character == " " || character == "\t" {
                if started { words.append(current); current = ""; started = false }
            } else { current.append(character); started = true }
        }
        guard quote == nil, !escaped else { return nil }
        if started { words.append(current) }
        return words
    }

    private static func infer(from sample: String, clipped: Bool) -> DocumentLanguage? {
        let text = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.first else { return nil }
        if (first == "{" || first == "["), !clipped,
           (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return .json }
        if text.hasPrefix("diff --git ") {
            let header = text.prefix(while: { !$0.isNewline })
            if header.contains(" b/") { return .diff }
        }
        if text.hasPrefix("--- ") {
            let lines = text.split(maxSplits: 8, whereSeparator: \.isNewline)
            if lines.count >= 3, lines[1].hasPrefix("+++ "), lines[2].hasPrefix("@@ ") { return .diff }
        }
        if first == "<" {
            if matches(htmlDoctype, text) { return .html }
            if matches(xmlHeader, text) { return .xml }
        }
        if matches(shellHeader, text) { return .shell }
        if matches(goHeader, text), matches(goBody, text) { return .go }
        return nil
    }

    private static func whole(_ text: String) -> NSRange { NSRange(location: 0, length: text.utf16.count) }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: whole(text)) != nil
    }
}
