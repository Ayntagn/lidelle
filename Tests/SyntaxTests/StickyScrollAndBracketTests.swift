import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class StickyScrollAndBracketTests: XCTestCase {
    func testScopeHeadersInEveryGrammar() throws {
        let fixtures: [(DocumentLanguage, String, [Int])] = [
            (.go, "package p\nfunc f() {\n g := func() {\n println(1)\n }\n _ = g\n}", [2, 3]),
            (.swift, "struct S {\n func f() {\n print(1)\n }\n}", [1, 2]),
            (.rust, "impl S {\n fn f() {\n print(1);\n }\n}", [1, 2]),
            (.typescript, "class S {\n f() {\n print(1);\n }\n}", [1, 2]),
            (.python, "class S:\n def f(self):\n  print(1)\n", [1, 2]),
        ]
        for (language, source, lines) in fixtures {
            let tree = try snapshot(source, language)
            let offset = (source as NSString).range(of: "print").location
            XCTAssertEqual(tree.stickyHeaders(at: offset).map(\.line), lines, "\(language)")
            let header = (source as NSString).range(of: language == .go ? "g :=" : "f(").location
            XCTAssertFalse(tree.stickyHeaders(at: header).contains { $0.line == lines.last })
        }
    }

    func testBracketsSkipLiteralsAndCommentsAcrossViewport() throws {
        let source = "package p\nfunc f() {\n x := []int{g(1)}\n println(\"[)]\", '(') // {\n}"
        let tree = try snapshot(source, .go)
        let text = source as NSString
        let opening = text.range(of: "{\n").location
        let closing = text.length - 1
        XCTAssertEqual(tree.bracketPair(at: closing)?.opening.location, opening)
        XCTAssertNil(tree.bracketPair(at: text.range(of: "[)]").location))
        XCTAssertNil(tree.bracketPair(at: text.range(of: "'('").location + 1))
        XCTAssertTrue(tree.stickyHeaders(at: text.range(of: "[)]").location).isEmpty)
        XCTAssertTrue(tree.stickyHeaders(at: text.range(of: "//").location).isEmpty)
        let call = text.range(of: "g(1)")
        XCTAssertEqual(tree.bracketTokens(in: call).map(\.depth), [2, 2])
        XCTAssertNil(try snapshot("def f(", .python).bracketPair(at: 5))
    }

    func testStringsSkippedInEveryGrammarAndDeepScopesStayBounded() throws {
        for (language, source) in [
            (DocumentLanguage.swift, #"let x = f([1, 2], "[]")"#),
            (.rust, #"let x = f([1, 2], r"[]");"#),
            (.typescript, "const x = f([1, 2], `[]`);"),
            (.python, "x = f([1, 2], '''[]''')"),
        ] {
            let tree = try snapshot(source, language)
            let text = source as NSString
            let literal = text.range(of: "[]")
            let array = text.range(of: "[1, 2]")
            XCTAssertNil(tree.bracketPair(at: literal.location), "\(language)")
            XCTAssertTrue(tree.bracketTokens(in: literal).isEmpty, "\(language)")
            XCTAssertEqual(tree.bracketTokens(in: array).map(\.depth), [1, 1], "\(language)")
        }
        let nested = "class Outer:\n class Middle:\n  class Inner:\n   def method(self):\n    work()\n"
        let offset = (nested as NSString).range(of: "work").location
        let headers = try snapshot(nested, .python).stickyHeaders(at: offset)
        XCTAssertEqual(headers.map(\.line), [1, 2, 3])
        XCTAssertEqual(headers.map(\.text), ["class Outer:", "class Middle:", "class Inner:"])
    }

    private func snapshot(_ text: String, _ language: DocumentLanguage) throws -> TreeSitterHighlightSnapshot {
        try TreeSitterDocumentSession(language: language, content: text, revision: 0, registry: .shared).snapshot()
    }
}
