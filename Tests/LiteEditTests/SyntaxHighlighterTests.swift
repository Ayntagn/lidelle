import AppKit
import XCTest
@testable import LiteEdit

final class SyntaxHighlighterTests: XCTestCase {
    func testGoHighlighting() {
        assertHighlighting(
            .go, "package main\nfunc hello(msg string) {\n    print(`中文🙂`)\n    value := 42\n}\n// remark",
            tokens: [
                ("package", Theme.keyword), ("hello", Theme.function), ("string", Theme.type),
                ("`中文🙂`", Theme.string), ("42", Theme.number), ("// remark", Theme.comment),
                ("main", Theme.foreground),
            ]
        )
    }

    func testSwiftHighlighting() {
        assertHighlighting(
            .swift, "import Foundation\nlet message: String = \"中文🙂\"\nlet count = 42\n// remark",
            tokens: [
                ("import", Theme.keyword), ("String", Theme.type), ("\"中文🙂\"", Theme.string),
                ("42", Theme.number), ("// remark", Theme.comment),
            ]
        )
    }

    func testMarkdownEmphasisAndFencedCodePrecedence() {
        assertHighlighting(
            .markdown, "# Notes\r\n**bold** *italic* __strong__ _emphasis_ `inline`\r\n```go\r\n**code** 中文🙂\r\n```",
            tokens: [
                ("# Notes", Theme.keyword), ("**bold**", Theme.function), ("*italic*", Theme.type),
                ("__strong__", Theme.function), ("_emphasis_", Theme.type), ("`inline`", Theme.string),
                ("```go\r\n**code** 中文🙂\r\n```", Theme.string),
            ]
        )
    }

    func testJSONHighlighting() {
        assertHighlighting(
            .json, "{\"key\": \"中文🙂\", \"enabled\": true, \"count\": 42}",
            tokens: [
                ("\"key\"", Theme.string), (":", Theme.function), ("\"中文🙂\"", Theme.string),
                ("true", Theme.keyword), ("42", Theme.number), ("{", Theme.foreground),
            ]
        )
    }

    func testRustHighlighting() {
        assertHighlighting(
            .rust, "fn run() {\n    let count: u16 = 42;\n    println!(\"中文🙂\");\n}\n// remark",
            tokens: [
                ("fn", Theme.keyword), ("u16", Theme.type), ("42", Theme.number),
                ("println!", Theme.function), ("\"中文🙂\"", Theme.string), ("// remark", Theme.comment),
            ]
        )
    }

    func testPythonHighlighting() {
        assertHighlighting(
            .python, "@decorator\ndef hello():\n    return '中文🙂', False\n# remark",
            tokens: [
                ("@decorator", Theme.type), ("def", Theme.keyword), ("hello", Theme.function),
                ("return", Theme.keyword), ("'中文🙂'", Theme.string), ("False", Theme.number),
                ("# remark", Theme.comment),
            ]
        )
    }

    func testPartialRangeExpandsToItsUTF16LineAndClearsStaleColor() {
        let text = "中文🙂\r\nlet value = 42\r\nreturn"
        let storage = NSTextStorage(string: text, attributes: [.foregroundColor: Theme.comment])
        let range = (text as NSString).range(of: "value")
        let highlighter = SyntaxHighlighter(language: .swift)
        highlighter.highlight(storage, in: NSRange(location: range.location + 1, length: 1))

        assertColor(Theme.keyword, token: "let", in: storage)
        assertColor(Theme.foreground, token: "value", in: storage)
        assertColor(Theme.number, token: "42", in: storage)
        assertColor(Theme.comment, token: "中文🙂", in: storage)
        assertColor(Theme.comment, token: "return", in: storage)
        XCTAssertEqual(storage.string, text)
    }

    func testPlainTextResetAndEmptyStorage() {
        let highlighter = SyntaxHighlighter(language: .plainText)
        let empty = NSTextStorage()
        highlighter.highlight(empty, in: NSRange(location: 0, length: 0))
        XCTAssertEqual(empty.length, 0)

        let storage = NSTextStorage(string: "let 中文🙂", attributes: [.foregroundColor: Theme.keyword])
        highlighter.highlight(storage, in: NSRange(location: 0, length: storage.length))
        assertColor(Theme.foreground, token: storage.string, in: storage)
        XCTAssertEqual(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, Theme.editorFont)
    }

    private func assertHighlighting(
        _ language: Document.Language, _ text: String, tokens: [(String, NSColor)],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let storage = NSTextStorage(string: text)
        let highlighter = SyntaxHighlighter(language: language)
        storage.beginEditing()
        highlighter.highlight(storage, in: NSRange(location: 0, length: storage.length))
        storage.endEditing()

        XCTAssertEqual(storage.string, text, file: file, line: line)
        for (token, color) in tokens {
            assertColor(color, token: token, in: storage, file: file, line: line)
        }
    }

    private func assertColor(
        _ color: NSColor, token: String, in storage: NSTextStorage,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let range = (storage.string as NSString).range(of: token)
        XCTAssertNotEqual(range.location, NSNotFound, "Missing token \(token)", file: file, line: line)
        guard range.location != NSNotFound else { return }
        storage.enumerateAttribute(.foregroundColor, in: range) { value, run, _ in
            XCTAssertEqual(value as? NSColor, color, "\(token) at \(run)", file: file, line: line)
        }
    }
}
