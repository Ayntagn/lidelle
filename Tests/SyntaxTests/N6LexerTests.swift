import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class N6LexerTests: XCTestCase {
    func testTierTwoLanguagesResumeAfterMidFileEdits() throws {
        let fixtures: [(DocumentLanguage, String)] = [
            (.c, "const int value = 42; /* note */"), (.cpp, "constexpr auto value = 42; /* note */"),
            (.objectiveC, "@interface Name : NSObject"), (.java, "public class Name { int value = 42; }"),
            (.kotlin, "val value = 42 // note"), (.csharp, "public record Name(int Value);"),
            (.zig, "const value: u32 = 42; // note"), (.javascript, "const view = <Box name=\"中文🙂\" />;"),
            (.ruby, "def value = 42 # note"), (.lua, "local value = 42 -- note"),
            (.shell, "echo \"$USER\" # note"), (.dockerfile, "RUN echo \"$USER\""),
            (.makefile, "\techo \"$USER\""), (.cmake, "add_library(module STATIC module.c) # note"),
            (.just, "\techo \"$USER\""), (.diff, "+中文🙂 note"),
            (.json, "{\"value\": [42, true, null]}"), (.jsonc, "{\"value\": 42} // note"),
            (.yaml, "value: [42, true, null] # note"), (.toml, "value = 42 # note"),
            (.sql, "SELECT value FROM table_name; -- note"), (.protobuf, "string value = 42; // note"),
            (.graphql, "query Example { value } # note"), (.ini, "[中文🙂 section]"),
            (.hcl, "variable \"value\" { default = 42 }"), (.nginx, "server { listen 443 ssl; } # note"),
            (.html, "<strong title=\"中文🙂\">hi</strong>"), (.css, ".view { color: #ff00ff; }"),
            (.scss, "$color: #ff00ff; // note"), (.xml, "<root value=\"中文🙂\"/>"),
            (.markdown, "# 中文🙂 heading"),
        ]
        for (language, line) in fixtures {
            var text = String(repeating: line + "\r\n", count: 200)
            let session = try XCTUnwrap(ResumableLexerSession(language: language, content: text, revision: 0))
            XCTAssertFalse(session.snapshot().tokens(in: NSRange(location: 0, length: line.utf16.count)).isEmpty,
                           language.rawValue)
            let middle = 100 * (line.utf16.count + 2)
            try assertEdit(session, text: &text, old: NSRange(location: middle, length: 0), replacement: "中文🙂\r\n")
            try assertEdit(session, text: &text, old: NSRange(location: middle, length: 7), replacement: "")
        }
    }

    func testEmbeddedModesAndMultilineBlocksSurviveCheckpointBoundaries() throws {
        let body = String(repeating: "中文🙂\r\n", count: 150)
        let fixtures: [(DocumentLanguage, String, String, SyntaxTokenRole)] = [
            (.objectiveC, "@interface C\r\n/*\r\n" + body + "*/\r\n@\"objc文字🙂\"; [object send];", "@\"objc文字🙂\"", .string),
            (.objectiveC, "@implementation C\r\n[object\r\n" + body + "send:argument];\r\n@end", "send", .function),
            (.cpp, "auto quote = u8R\"text(\r\n" + body + "raw body\r\n)text\";", "raw body", .string),
            (.kotlin, "val a = /* outer\r\n/* inner\r\n*/\r\n" + body + "still outer */\r\n42", "still outer", .comment),
            (.lua, "local a = [=[\r\n" + body + "literal body\r\n]=]", "literal body", .string),
            (.markdown, "```ts\r\n/*\r\n" + body + "comment body */\r\nconst x: number = 42\r\n```", "comment body", .comment),
            (.markdown, "~~~py\r\nvalue = '''\r\n" + body + "literal body\r\n'''\r\n~~~", "literal body", .string),
            (.html, "<script\r\n lang=\"ts\">/*\r\n" + body + "comment body */</SCRIPT><style lang=scss>$tone: #f00;</style>", "$tone", .variable),
            (.html, "<script>const x = `\r\n" + body + "template body`;</script>", "template body", .string),
            (.html, "<style>/*\r\n" + body + "style body */</style>", "style body", .comment),
            (.makefile, "all:\r\n\tcat <<'EOF'\r\n" + body + "literal body\r\nEOF\r\n\techo $USER", "literal body", .string),
            (.dockerfile, "RUN cat <<'EOF'\r\n" + body + "literal body\r\nEOF\r\nRUN echo $USER", "literal body", .string),
        ]
        for (language, source, needle, role) in fixtures {
            var text = source + "\r\n" + String(repeating: "trailing 中文🙂\r\n", count: 150)
            let session = try XCTUnwrap(ResumableLexerSession(language: language, content: text, revision: 0))
            XCTAssertTrue(session.snapshot().tokens(in: (text as NSString).range(of: needle)).contains { $0.role == role },
                          "\(language.rawValue): \(needle)")
            let firstLineEnd = (text as NSString).range(of: "\r\n").location
            try assertEdit(session, text: &text, old: NSRange(location: 0, length: firstLineEnd), replacement: "plain")
            try assertEdit(session, text: &text, old: NSRange(location: 0, length: 5),
                           replacement: (source as NSString).substring(to: firstLineEnd))
        }
    }

    private func assertEdit(
        _ session: ResumableLexerSession, text: inout String, old: NSRange, replacement: String
    ) throws {
        text = (text as NSString).replacingCharacters(in: old, with: replacement)
        let edit = SyntaxEdit(oldRange: old, newRange: NSRange(location: old.location, length: replacement.utf16.count))
        _ = try session.applyEdit(edit, content: text, revision: session.revision + 1)
        let incremental = session.snapshot()
        let clean = try XCTUnwrap(ResumableLexerSession(language: session.language, content: text, revision: 0)).snapshot()
        let length = text.utf16.count
        XCTAssertEqual(incremental.tokens(in: NSRange(location: 0, length: length)),
                       clean.tokens(in: NSRange(location: 0, length: length)), session.language.rawValue)
        for start in stride(from: 0, to: length, by: 127) {
            let window = NSRange(location: start, length: min(91, length - start))
            XCTAssertEqual(incremental.tokens(in: window), clean.tokens(in: window), session.language.rawValue)
        }
    }
}
