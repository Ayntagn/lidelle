import Foundation
import XCTest
import LiteEditCore
@testable import LiteEditSyntax

final class TreeSitterTests: XCTestCase {
    func testNestedInterpolationKeepsPaintPrecedence() throws {
        let text = "const value = `outer ${`inner ${format(7)}`}`;"
        let snapshot = try TreeSitterDocumentSession(language: .typescript, content: text, revision: 0, registry: .shared).snapshot()
        let tokens = snapshot.tokens(in: NSRange(location: 0, length: snapshot.length))
        for (lexeme, role) in [("outer", SyntaxTokenRole.string), ("inner", .string), ("format", .function), ("7", .number)] {
            let offset = (text as NSString).range(of: lexeme).location
            XCTAssertEqual(tokens.last(where: { NSLocationInRange(offset, $0.range) })?.role, role, lexeme)
        }
    }
    func testVendoredQueriesCompileLazilyAndAreCached() throws {
        let registry = LanguageRegistry()
        XCTAssertTrue(registry.loadedLanguages.isEmpty)
        XCTAssertNil(try registry.grammar(for: .json))
        XCTAssertTrue(registry.loadedLanguages.isEmpty)

        for language in [DocumentLanguage.go, .swift, .rust, .typescript, .python] {
            let grammar = try XCTUnwrap(registry.grammar(for: language))
            XCTAssertTrue(grammar === (try registry.grammar(for: language)))
            XCTAssertTrue(registry.loadedLanguages.contains(language))
        }
        XCTAssertEqual(registry.loadedLanguages.count, 5)
    }

    func testTreeSitterHighlightsAllSupportedLanguages() throws {
        let fixtures: [(DocumentLanguage, String, [(String, SyntaxTokenRole)])] = [
            (.go, "package sample\nfunc render(value int) {\n /* note */\n println(`line`)\n _ = 42\n}",
             [("func", .keyword), ("int", .type), ("render", .function), ("`line`", .string),
              ("/* note */", .comment), ("42", .number)]),
            (.swift, "func render(_ x: Int) {\n print(\"text\")\n let n = 42 // note\n}",
             [("func", .keyword), ("Int", .type), ("render", .function), ("\"text\"", .string),
              ("// note", .comment), ("42", .number)]),
            (.rust, "fn render(x: u32) {\n let s = \"text\";\n let n = 42; // note\n}",
             [("fn", .keyword), ("u32", .type), ("render", .function), ("\"text\"", .string),
              ("// note", .comment), ("42", .number)]),
            (.typescript, "interface Model {}\nfunction Render(x: number) {\n const s = 'text';\n return 42; // note\n}",
             [("interface", .keyword), ("number", .type), ("Render", .function), ("'text'", .string),
              ("// note", .comment), ("42", .number)]),
            (.python, "def render(x: str):\n    text = 'text'\n    return 42  # note",
             [("def", .keyword), ("str", .type), ("render", .function), ("'text'", .string),
              ("# note", .comment), ("42", .number)]),
        ]
        for (language, text, expected) in fixtures {
            let tokens = try session(language, text).snapshot().tokens(in: whole(text))
            for (token, role) in expected {
                assertPainted(token, role: role, in: text, tokens: tokens)
            }
        }
    }

    func testViewportFindsMultilineCapturesWithExactUTF16Offsets() throws {
        let go = "package sample\r\nvar s = `中文👩‍💻\r\nreturn 42🙂\r\nend`\r\n/* 中文\r\nfunc 👩‍💻 */\r\nvar n = 42\r\n"
        let python = "name = 1\r\ntext = \"\"\"中文👩‍💻\r\nreturn 42🙂\r\nend\"\"\"\r\n"
        let fixtures: [(DocumentLanguage, String, String, String, SyntaxTokenRole)] = [
            (.go, go, "return 42🙂", "`中文👩‍💻\r\nreturn 42🙂\r\nend`", .string),
            (.go, go, "func 👩‍💻", "/* 中文\r\nfunc 👩‍💻 */", .comment),
            (.python, python, "return 42🙂", "\"\"\"中文👩‍💻\r\nreturn 42🙂\r\nend\"\"\"", .string),
        ]
        for (language, text, viewport, capture, role) in fixtures {
            let ns = text as NSString
            let tokens = try session(language, text).snapshot().tokens(in: ns.range(of: viewport))
            let span = try XCTUnwrap(tokens.last { $0.role == role })
            XCTAssertEqual(span.range, ns.range(of: capture))
            XCTAssertEqual(ns.substring(with: span.range), capture)
            assertPainted(viewport, role: role, in: text, tokens: tokens)
        }
    }

    func testIncrementalEditsMatchFullParseAndKeepChangedRangesLocal() throws {
        for (language, initial, needle, replacement) in [
            (DocumentLanguage.go, "package p\r\nvar before = `👩‍💻中文`\r\nvar edited = 42\r\nvar after = 123\r\n",
             "42", "len(\"新🙂\")\r\nvar extra = 9"),
            (.swift, "let before = \"👩‍💻中文\"\r\nlet edited = 42\r\nlet after = 123\r\n",
             "42", "\"新🙂\"\r\nlet extra = 9"),
        ] {
            let incremental = try session(language, initial)
            let oldRange = (initial as NSString).range(of: needle)
            let edit = SyntaxEdit(oldRange: oldRange,
                                  newRange: NSRange(location: oldRange.location, length: replacement.utf16.count))
            let updated = (initial as NSString).replacingCharacters(in: oldRange, with: replacement)
            let changes = try incremental.applyEdit(edit, content: updated, revision: 1)
            XCTAssertFalse(changes.isEmpty)
            XCTAssertTrue(changes.allSatisfy {
                $0.location >= oldRange.location && NSMaxRange($0) < (updated as NSString).range(of: "after").location
            }, "\(language): \(changes)")
            XCTAssertEqual(incremental.revision, 1)
            let fresh = try session(language, updated)
            XCTAssertEqual(incremental.snapshot().tokens(in: whole(updated)), fresh.snapshot().tokens(in: whole(updated)))
        }
    }

    func testTypeScriptPredicatesAndCapturePrecedence() throws {
        let text = "function Render() { require('ok'); let ordinary = UPPER; return console; }"
        let tokens = try session(.typescript, text).snapshot().tokens(in: whole(text))
        for (token, role) in [("Render", SyntaxTokenRole.function), ("require", .function),
                              ("ordinary", .variable), ("UPPER", .constant), ("console", .variable)] {
            assertPainted(token, role: role, in: text, tokens: tokens)
        }
        XCTAssertFalse(tokens.contains { $0.role == .constant && $0.range == (text as NSString).range(of: "ordinary") })
    }

    func testChangingAnArrowFunctionInvalidatesItsNameOnThePreviousLine() throws {
        let initial = "const render =\n    () => 42;\n\nconst other = 0;\n"
        let incremental = try session(.typescript, initial)
        let name = (initial as NSString).range(of: "render")
        XCTAssertEqual(incremental.snapshot().tokens(in: name).last?.role, .function)
        let oldRange = (initial as NSString).range(of: "() => 42")
        let edit = SyntaxEdit(oldRange: oldRange, newRange: NSRange(location: oldRange.location, length: 2))
        let updated = (initial as NSString).replacingCharacters(in: oldRange, with: "42")
        let changes = try incremental.applyEdit(edit, content: updated, revision: 1)
        XCTAssertEqual(incremental.snapshot().tokens(in: name).last?.role, .variable)
        XCTAssertTrue(changes.contains { NSIntersectionRange($0, name) == name }, "\(changes)")
    }

    func testNestedTypeScriptTemplateExpressionsKeepTheirOwnSyntax() throws {
        let text = "const result = `outer ${`inner ${call(42)}`}`;"
        let tokens = try session(.typescript, text).snapshot().tokens(in: whole(text))
        assertPainted("outer", role: .string, in: text, tokens: tokens)
        assertPainted("inner", role: .string, in: text, tokens: tokens)
        assertPainted("call", role: .function, in: text, tokens: tokens)
        assertPainted("42", role: .number, in: text, tokens: tokens)
    }

    private func session(_ language: DocumentLanguage, _ text: String) throws -> TreeSitterDocumentSession {
        try TreeSitterDocumentSession(language: language, content: text, revision: 0, registry: .shared)
    }

    private func whole(_ text: String) -> NSRange {
        NSRange(location: 0, length: text.utf16.count)
    }

    private func assertPainted(
        _ token: String, role: SyntaxTokenRole, in text: String, tokens: [SyntaxTokenSpan],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let range = (text as NSString).range(of: token)
        XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
        guard range.location != NSNotFound else { return }
        let actual = (range.location..<NSMaxRange(range)).map { offset in
            tokens.last { NSLocationInRange(offset, $0.range) }?.role
        }
        XCTAssertTrue(actual.allSatisfy { $0 == role }, "\(token) expected \(role), got \(actual)", file: file, line: line)
    }
}
