import Foundation
import LiteEditCore

package struct RegexSyntaxEngine: SyntaxHighlightingEngine {
    private let rules: [(NSRegularExpression, SyntaxTokenRole)]

    // Static initialization is thread-safe and compiles each language on first use.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var engines: [DocumentLanguage: RegexSyntaxEngine] = [:]

        func engine(for language: DocumentLanguage) -> RegexSyntaxEngine {
            lock.lock()
            defer { lock.unlock() }
            if let engine = engines[language] { return engine }
            let engine = RegexSyntaxEngine(language: language)
            engines[language] = engine
            return engine
        }
    }

    private static let cache = Cache()

    package static func cached(for language: DocumentLanguage) -> RegexSyntaxEngine {
        cache.engine(for: language)
    }

    package init(language: DocumentLanguage) {
        rules = Self.buildRules(for: language)
    }

    package func enumerateTokens(in text: String, range requestedRange: NSRange,
                                 _ visit: (SyntaxTokenSpan) -> Void) {
        let string = text as NSString
        guard string.length > 0, requestedRange.location >= 0,
              requestedRange.location <= string.length, requestedRange.length >= 0 else { return }
        let length = min(requestedRange.length, string.length - requestedRange.location)
        let range = string.lineRange(for: NSRange(location: requestedRange.location, length: length))
        guard range.length > 0 else { return }

        visit(SyntaxTokenSpan(range: range, role: .plain))
        enumerateLineTokens(in: text, range: range, visit)
    }

    func enumerateLineTokens(in text: String, range: NSRange, _ visit: (SyntaxTokenSpan) -> Void) {
        for (regex, role) in rules {
            regex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
                guard let match else { return }
                visit(SyntaxTokenSpan(range: match.range, role: role))
            }
        }
    }

    // MARK: - Rule builder


    private static func buildRules(for lang: DocumentLanguage) -> [(NSRegularExpression, SyntaxTokenRole)] {
        let defs: [(String, SyntaxTokenRole)]
        switch lang {
        case .swift:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b(import|class|struct|enum|protocol|extension|func|var|let|if|else|guard|switch|case|default|for|while|repeat|return|break|continue|throw|throws|try|catch|do|in|as|is|self|Self|super|init|deinit|static|override|private|public|internal|fileprivate|open|final|lazy|weak|unowned|mutating|async|await|actor|some|any|where|typealias|defer|indirect)\\b", .keyword),
                ("\\b(String|Int|Double|Float|Bool|Array|Dictionary|Set|Optional|Result|Error|Void|Any|AnyObject|Never|Data|Date|URL|UUID)\\b", .type),
                ("\\b(true|false|nil)\\b", .number),
                ("\\b\\d+(\\.\\d+)?\\b|\\b0x[0-9a-fA-F]+\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*\\(", .function),
                ("@\\w+", .type),
            ]
        case .python:
            defs = [
                ("\"\"\"[\\s\\S]*?\"\"\"", .string),
                ("'''[\\s\\S]*?'''", .string),
                ("#.*$", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("\\b(import|from|class|def|return|if|elif|else|for|while|break|continue|pass|raise|try|except|finally|with|as|yield|lambda|global|nonlocal|assert|del|in|not|and|or|is|async|await|match|case)\\b", .keyword),
                ("\\b(True|False|None)\\b", .number),
                ("\\b(int|float|str|bool|list|dict|set|tuple|range|print|len|super|type|object)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*\\(", .function),
                ("@\\w[\\w.]*", .type),
            ]
        case .javascript, .typescript:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("`(?:[^`\\\\]|\\\\.)*`", .string),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("\\b(import|export|from|default|const|let|var|function|return|if|else|for|while|do|break|continue|switch|case|throw|try|catch|finally|new|delete|typeof|instanceof|in|of|class|extends|super|this|yield|async|await|static|get|set|interface|type|enum|implements)\\b", .keyword),
                ("\\b(true|false|null|undefined|NaN|Infinity)\\b", .number),
                ("\\b(Array|Object|String|Number|Boolean|Function|Promise|Map|Set|RegExp|Date|Error|JSON|Math|console)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b|\\b0x[0-9a-fA-F]+\\b", .number),
                ("\\b([a-zA-Z_$][\\w$]*)\\s*\\(", .function),
                ("=>", .keyword),
            ]
        case .html:
            defs = [
                ("<!--[\\s\\S]*?-->", .comment),
                ("\"[^\"]*\"", .string),
                ("'[^']*'", .string),
                ("</?[a-zA-Z][\\w-]*", .keyword),
                ("/>|>", .keyword),
                ("\\b[a-zA-Z-]+=", .function),
            ]
        case .css, .scss:
            defs = [
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("#[0-9a-fA-F]{3,8}\\b", .number),
                ("\\b\\d+(\\.\\d+)?(px|em|rem|%|vh|vw|s|ms)?\\b", .number),
                ("[.#][a-zA-Z_-][\\w-]*", .function),
                ("@(media|import|keyframes|font-face|supports)\\b", .keyword),
            ]
        case .json, .jsonc:
            defs = [
                ("\"(?:[^\"\\\\]|\\\\.)*\"\\s*:", .function),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b(true|false|null)\\b", .keyword),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
            ] + (lang == .jsonc ? [("//.*$", .comment), ("/\\*[\\s\\S]*?\\*/", .comment)] : [])
        case .rust:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b(fn|let|mut|const|static|struct|enum|impl|trait|type|use|mod|pub|crate|super|self|Self|where|as|in|for|while|loop|if|else|match|return|break|continue|move|ref|async|await|dyn|unsafe|extern)\\b", .keyword),
                ("\\b(true|false)\\b", .number),
                ("\\b(i8|i16|i32|i64|i128|isize|u8|u16|u32|u64|u128|usize|f32|f64|bool|char|str|String|Vec|Option|Result|Box|Rc|Arc|HashMap)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b|\\b0x[0-9a-fA-F]+\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*[!(]", .function),
            ]
        case .go:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("`[^`]*`", .string),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b(package|import|func|return|var|const|type|struct|interface|map|chan|go|defer|if|else|for|range|switch|case|default|break|continue|fallthrough|select|nil)\\b", .keyword),
                ("\\b(true|false|iota)\\b", .number),
                ("\\b(int|int8|int16|int32|int64|uint|uint8|uint16|uint32|uint64|float32|float64|byte|rune|string|bool|error|any)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*\\(", .function),
            ]
        case .markdown:
            defs = [
                ("^>+\\s?.*$", .comment),
                ("^\\s*(\\*{3,}|-{3,}|_{3,})\\s*$", .comment),
                ("^\\s*[\\-\\*+]\\s", .keyword),
                ("^\\s*\\d+\\.\\s", .keyword),
                ("!?\\[([^\\]]+)\\]\\(([^)]+)\\)", .type),
                ("(?<!\\*)\\*(?![\\s*])[^*\\n]+?(?<![\\s*])\\*(?!\\*)", .type),
                ("(?<!\\w)_(?![\\s_])[^_\\n]+?(?<![\\s_])_(?!\\w)", .type),
                ("\\*\\*(?:[^*\\n]|\\*(?!\\*))+?\\*\\*", .function),
                ("__(?:[^_\\n]|_(?!_))+?__", .function),
                ("^#{1,6}\\s+.*$", .keyword),
                ("`[^`\\n]+`", .string),
                ("```[\\s\\S]*?```", .string),
            ]
        case .shell:
            defs = [
                ("#.*$", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'[^']*'", .string),
                ("\\b(if|then|else|elif|fi|for|while|do|done|case|esac|in|function|return|exit|local|export|source|alias)\\b", .keyword),
                ("\\$\\{?[a-zA-Z_]\\w*\\}?", .type),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
                ("\\b(echo|cd|ls|pwd|mkdir|rm|cp|mv|cat|grep|sed|awk|find|sort|chmod|curl|wget|git)\\b", .function),
            ]
        case .yaml:
            defs = [
                ("#.*$", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'[^']*'", .string),
                ("^[a-zA-Z_][\\w.-]*:", .function),
                ("\\b(true|false|yes|no|null|~)\\b", .keyword),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
            ]
        case .xml:
            defs = [
                ("<!--[\\s\\S]*?-->", .comment),
                ("\"[^\"]*\"", .string),
                ("'[^']*'", .string),
                ("</?[a-zA-Z][\\w:._-]*", .keyword),
                ("/>|>", .keyword),
            ]
        case .sql:
            defs = [
                ("--.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("\\b(?i)(SELECT|FROM|WHERE|INSERT|INTO|UPDATE|SET|DELETE|CREATE|DROP|ALTER|TABLE|JOIN|LEFT|RIGHT|INNER|ON|AS|AND|OR|NOT|IN|BETWEEN|LIKE|IS|NULL|EXISTS|HAVING|GROUP|BY|ORDER|ASC|DESC|LIMIT|OFFSET|UNION|DISTINCT|CASE|WHEN|THEN|ELSE|END|VALUES|COUNT|SUM|AVG|MIN|MAX)\\b", .keyword),
                ("\\b(?i)(INT|INTEGER|BIGINT|VARCHAR|TEXT|BOOLEAN|DATE|TIMESTAMP|FLOAT|DECIMAL|SERIAL)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
            ]
        case .c, .cpp, .objectiveC:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("#\\s*(include|define|ifdef|ifndef|endif|if|else|elif|pragma)\\b.*$", .type),
                ("\\b(auto|break|case|char|const|continue|default|do|double|else|enum|extern|float|for|goto|if|int|long|register|return|short|signed|sizeof|static|struct|switch|typedef|union|unsigned|void|volatile|while|inline|class|namespace|template|typename|virtual|public|private|protected|override|new|delete|this|try|catch|throw|using|nullptr|constexpr|noexcept)\\b", .keyword),
                ("\\b(true|false|NULL|nullptr)\\b", .number),
                ("\\b(size_t|int8_t|int16_t|int32_t|int64_t|uint8_t|uint16_t|uint32_t|uint64_t|bool|string|vector|map|set)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b|\\b0x[0-9a-fA-F]+\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*\\(", .function),
            ]
        case .java, .kotlin, .csharp:
            defs = [
                ("//.*$", .comment),
                ("/\\*[\\s\\S]*?\\*/", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b(abstract|break|case|catch|class|continue|default|do|else|enum|extends|final|finally|for|if|implements|import|instanceof|interface|new|package|private|protected|public|return|static|super|switch|this|throw|throws|try|volatile|while|var|yield)\\b", .keyword),
                ("\\b(true|false|null)\\b", .number),
                ("\\b(boolean|byte|char|double|float|int|long|short|void|String|Integer|Long|Double|Object|List|Map|Set|Optional)\\b", .type),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
                ("\\b([a-zA-Z_]\\w*)\\s*\\(", .function),
                ("@[a-zA-Z_]\\w*", .type),
            ]
        case .ruby:
            defs = [
                ("#.*$", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'(?:[^'\\\\]|\\\\.)*'", .string),
                ("\\b(alias|and|begin|break|case|class|def|do|else|elsif|end|ensure|false|for|if|in|module|next|nil|not|or|redo|rescue|retry|return|self|super|then|true|undef|unless|until|when|while|yield|require|include)\\b", .keyword),
                (":[a-zA-Z_]\\w*", .string),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
                ("@{1,2}[a-zA-Z_]\\w*", .type),
            ]
        case .toml:
            defs = [
                ("#.*$", .comment),
                ("\"\"\"[\\s\\S]*?\"\"\"", .string),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("'[^']*'", .string),
                ("^\\s*\\[{1,2}[^\\]]*\\]{1,2}", .keyword),
                ("^\\s*[a-zA-Z_][\\w.-]*\\s*=", .function),
                ("\\b(true|false)\\b", .number),
                ("\\b\\d+(\\.\\d+)?\\b", .number),
            ]
        case .ini:
            defs = [
                ("^\\s*[#;].*$", .comment),
                ("^\\s*\\[[^\\n]+\\]", .keyword),
                ("^\\s*[A-Za-z_][\\w.-]*(?=\\s*[=:])", .property),
            ]
        case .makefile, .just:
            defs = [
                ("#.*$", .comment),
                ("^\\s*[A-Za-z0-9_.-]+(?=\\s*:)", .function),
                ("\\$\\([^\\n)]*\\)|\\$\\{[^\\n}]*\\}", .variable),
            ]
        case .dockerfile:
            defs = [
                ("^\\s*#.*$", .comment),
                ("(?i)^\\s*(FROM|RUN|CMD|LABEL|MAINTAINER|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL)\\b", .keyword),
            ]
        case .cmake:
            defs = [
                ("#.*$", .comment),
                ("\"(?:[^\"\\\\]|\\\\.)*\"", .string),
                ("\\b[A-Za-z_][A-Za-z_0-9]*(?=\\s*\\()", .function),
                ("\\$\\{[^\\n}]*\\}", .variable),
            ]
        case .diff:
            defs = [
                ("^(?:diff --git|@@|index |--- |\\+\\+\\+ ).*$", .keyword),
                ("^\\+(?!\\+\\+ ).*$", .string),
                ("^-(?!-- ).*$", .comment),
            ]
        case .zig, .lua, .protobuf, .graphql, .hcl, .nginx, .plainText:
            defs = []
        }

        return defs.compactMap { pattern, color in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else { return nil }
            return (regex, color)
        }
    }
}
