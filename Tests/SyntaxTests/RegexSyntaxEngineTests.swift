import Foundation
import XCTest
import LiteEditCore
import LiteEditSyntax

final class RegexSyntaxEngineTests: XCTestCase {
    func testRulesForAllLanguagesEmitExpectedRoles() {
        let fixtures: [(DocumentLanguage, String, String, SyntaxTokenRole)] = [
            (.swift, "let count = 42", "let", .keyword),
            (.python, "return False", "False", .number),
            (.javascript, "const n = 42", "const", .keyword),
            (.typescript, "interface Value {}", "interface", .keyword),
            (.html, "<div class='wide'>", "class=", .function),
            (.css, ".class { width: 20px; }", "20px", .number),
            (.json, "{\"text\": true}", "true", .keyword),
            (.markdown, "**bold** *italic*", "**bold**", .function),
            (.rust, "let n: u16 = 42;", "u16", .type),
            (.go, "package main", "package", .keyword),
            (.c, "unsigned size_t n;", "size_t", .type),
            (.cpp, "std::vector<int> v;", "vector", .type),
            (.objectiveC, "unsigned size_t n;", "size_t", .type),
            (.java, "class Main {}", "class", .keyword),
            (.kotlin, "class Main {}", "class", .keyword),
            (.csharp, "class Main {}", "class", .keyword),
            (.ruby, "puts :symbol", ":symbol", .string),
            (.shell, "echo \"$HOME\"", "$HOME", .type),
            (.xml, "<ns:node />", "<ns:node", .keyword),
            (.yaml, "enabled: true", "enabled:", .function),
            (.sql, "select value from item", "select", .keyword),
            (.toml, "[section]", "[section]", .keyword),
            (.jsonc, "{} // comment", "// comment", .comment),
            (.makefile, "all: install", "all", .function),
            (.dockerfile, "FROM scratch", "FROM", .keyword),
            (.cmake, "message(hello)", "message", .function),
            (.just, "build: compile", "build", .function),
            (.ini, "indent_size = 4", "indent_size", .property),
            (.diff, "@@ -1 +1 @@", "@@ -1 +1 @@", .keyword),
            (.scss, ".class { width: 20px; }", "20px", .number),
            // These profiles temporarily use plain text while the lexer builds its first snapshot.
            (.zig, "const value = 42", "const", .plain),
            (.lua, "local value = 42", "local", .plain),
            (.protobuf, "message Item {}", "message", .plain),
            (.graphql, "type Item {}", "type", .plain),
            (.hcl, "variable \"item\" {}", "variable", .plain),
            (.nginx, "server {}", "server", .plain),
            (.plainText, "return", "return", .plain),
        ]
        XCTAssertEqual(Set(fixtures.map(\.0)), Set(DocumentLanguage.allCases))
        for (language, text, token, expectedRole) in fixtures {
            let range = (text as NSString).range(of: token)
            var roles = Array<SyntaxTokenRole?>(repeating: nil, count: text.utf16.count)
            RegexSyntaxEngine.cached(for: language).enumerateTokens(
                in: text, range: NSRange(location: 0, length: roles.count)
            ) { span in
                for offset in span.range.location..<NSMaxRange(span.range) { roles[offset] = span.role }
            }
            XCTAssertTrue(roles[range.location..<NSMaxRange(range)].allSatisfy { $0 == expectedRole },
                          "\(language) token: \(token)")
        }
    }

    func testViewportExpansionEmitsOrderedMarkdownOverridesAndPlainReset() {
        let text = "中文🙂\r\n```\r\n**bold**\r\n```\r\nlast"
        let source = text as NSString
        let viewport = source.range(of: "```\r\n**bold**\r\n```")
        var spans: [SyntaxTokenSpan] = []
        RegexSyntaxEngine.cached(for: .markdown).enumerateTokens(in: text, range: viewport) { spans.append($0) }

        XCTAssertEqual(spans.first, SyntaxTokenSpan(range: NSRange(location: 6, length: 20), role: .plain))
        XCTAssertEqual(spans.last, SyntaxTokenSpan(range: viewport, role: .string))
        XCTAssertTrue(spans.contains(SyntaxTokenSpan(range: source.range(of: "**bold**"), role: .function)))
    }
}
