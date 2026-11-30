import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class N5SyntaxTests: XCTestCase {
    func testStructuralFoldsAndSelectionInTierOneLanguages() throws {
        let fixtures: [(DocumentLanguage, String, [FoldRegionKind])] = [
            (.go, "package p\nimport (\n \"fmt\"\n)\ntype S struct {\n v int\n}\n/* hi\n there */\nfunc (s S) f() {\n println(1)\n}\n", [.imports, .type, .comment, .method]),
            (.swift, "import Foundation\nimport Dispatch\nstruct S {\n func f() {\n print(1)\n }\n}\n", [.imports, .type, .method]),
            (.rust, "use a::{\n A, B,\n};\nimpl S {\n fn f() {\n print(1);\n }\n}\n", [.imports, .type, .method]),
            (.typescript, "import {\n A, B\n} from 'a';\nclass S {\n f() {\n print(1);\n }\n}\n", [.imports, .type, .method]),
            (.python, "from a import (\n A, B,\n)\nclass S:\n def f(self):\n  print(1)\n", [.imports, .type, .method]),
        ]
        for (language, source, kinds) in fixtures {
            let crlf = source.replacingOccurrences(of: "\n", with: "\r\n")
            let snapshot = try TreeSitterDocumentSession(language: language, content: crlf,
                                                          revision: 0, registry: .shared).snapshot()
            let text = crlf as NSString
            let regions = snapshot.foldRegions()
            XCTAssertEqual(regions.map(\.kind), kinds, language.rawValue)
            let map = TextCoordinateMap(crlf)
            for region in regions {
                XCTAssertLessThan(region.startLine, region.endLine)
                XCTAssertEqual(region.startUTF16, map.lineRange(forOneBasedLine: region.startLine)?.location)
                XCTAssertEqual(region.endUTF16, map.lineRange(forOneBasedLine: region.endLine).map(NSMaxRange))
            }

            let offset = text.range(of: "print").location + 2
            let ancestors = snapshot.selectionAncestors(containing: NSRange(location: offset, length: 0))
            XCTAssertEqual(ancestors.first.map(text.substring(with:)), language == .go ? "println" : "print")
            XCTAssertTrue(ancestors.contains { text.substring(with: $0).contains("(1)") })
            XCTAssertTrue(zip(ancestors, ancestors.dropFirst()).allSatisfy { $0.length < $1.length })
        }
    }

    @MainActor
    func testIndentAndMarkdownFoldsSkipBlankBlocksAndFencedHeadings() {
        let service = SyntaxService()
        let indentation = Document(content: "root\r\n\tchild\r\n\t\tleaf\r\n\r\npeer\r\n \r\nlast", language: .plainText)
        let indentRegions = service.foldRegions(for: indentation)
        XCTAssertEqual(indentRegions.map(\.startLine), [1, 2])
        XCTAssertEqual(indentRegions.map(\.endLine), [3, 3])

        let markdown = Document(content: "# First\n\n## Second\n```sh\n# example\n```\n\n# Empty\n\n# Last\nText\n", language: .markdown)
        let headingRegions = service.foldRegions(for: markdown)
        XCTAssertEqual(headingRegions.map(\.startLine), [1, 3, 10])
        XCTAssertEqual(headingRegions.map(\.endLine), [6, 6, 11])
        XCTAssertTrue(headingRegions.allSatisfy { $0.kind == .heading })

        let setext = Document(content: "Title\n=====\n\nSubheading\n---\nText\n", language: .markdown)
        XCTAssertEqual(service.foldRegions(for: setext).map(\.startLine), [1, 4])
    }

    @MainActor
    func testLargeFallbackFoldsPublishOnlyForCurrentRevision() async {
        let service = SyntaxService()
        let text = String(repeating: "parent\n  content\n", count: 5000)
        var document = Document(content: text, language: .ini)
        service.update(document, onFoldRegions: { XCTFail("Superseded fold request was published") }) { _ in }
        XCTAssertNil(service.availableFoldRegions(for: document))

        let ready = expectation(description: "Large fallback folds ready")
        document.updateContent("preamble\n" + text)
        service.update(document, onFoldRegions: { ready.fulfill() }) { _ in }
        XCTAssertNil(service.availableFoldRegions(for: document))
        await fulfillment(of: [ready], timeout: 5)
        let folds = service.availableFoldRegions(for: document)
        XCTAssertEqual(folds?.count, 5000)
        XCTAssertEqual(folds?.first?.startLine, 2)
    }

    @MainActor
    func testLargeTreeSitterSnapshotCanPaintBeforeFoldWalk() async {
        let service = SyntaxService()
        let source = String(repeating: "func f() {\n println(\"中文🙂\")\n}\n", count: 3000)
        let document = Document(content: source, language: .go)
        let parsed = expectation(description: "Go highlighting is ready")
        let folded = expectation(description: "Go fold regions are ready")
        service.update(document, onFoldRegions: { folded.fulfill() }) { _ in
            XCTAssertEqual(service.highlights(for: document, in: NSRange(location: 0, length: 15)).stage, .treeSitter)
            XCTAssertNil(service.availableFoldRegions(for: document))
            parsed.fulfill()
        }
        await fulfillment(of: [parsed, folded], timeout: 5, enforceOrder: true)
        XCTAssertEqual(service.availableFoldRegions(for: document)?.count, 3000)
    }

    func testCAndJSONCResumableTokensAcrossChangedCommentBoundaries() throws {
        for language in [DocumentLanguage.c, .jsonc] {
            let body = language == .c ? "const int value = 0x2a;\r\n" : "\"value\": [42, true, false, null],\r\n"
            var text = String(repeating: body, count: 180)
            text += "/*\r\n"
            text += String(repeating: "中文🙂 long commented line\r\n", count: 90)
            text += String(repeating: "x", count: 8192) + "🙂 */\r\n"
            text += String(repeating: body, count: 350)
            let session = try XCTUnwrap(ResumableLexerSession(language: language, content: text, revision: 0))
            let start = (text as NSString).range(of: "/*").location
            let deep = (text as NSString).range(of: "中文🙂", options: .backwards)
            XCTAssertEqual(session.snapshot().tokens(in: deep).map(\.role), [.comment])
            for (range, replacement) in [
                (NSRange(location: start, length: 2), "//"),
                (NSRange(location: start, length: 2), "/*"),
                (NSRange(location: start - 1, length: 1), "\n\n"),
                (NSRange(location: start, length: 1), ""),
            ] {
                try checkEdit(session, text: &text, range: range, replacement: replacement)
            }
        }
    }

    func testShellResumesWithQueuedHeredocsAndNestedQuotes() throws {
        let preamble = String(repeating: "echo 中文🙂\r\n", count: 145)
        var text = preamble + "cat <<-EOF <<'RAW'\r\n"
        text += String(repeating: "\t$USER $(echo \"$(printf \'ok\')\") 中文🙂\r\n", count: 150)
        text += "\tEOF\r\n$USER\r\nRAW\r\n"
        text += String(repeating: "echo continued \\\r\n # comment\r\n", count: 250)
        let shell = try XCTUnwrap(ResumableLexerSession(language: .shell, content: text, revision: 0))
        let original = shell.snapshot()
        let textView = text as NSString
        XCTAssertEqual(original.tokens(in: textView.range(of: "$USER")).map(\.role), [.variable])
        XCTAssertEqual(original.tokens(in: textView.range(of: "$USER", options: .backwards)).map(\.role), [.string])
        for (needle, replacement) in [("<<-EOF", "<<-END"), ("\tEOF", "\tEND"), ("<<'RAW'", "<<RAW"), ("$(printf", "$(echo")] {
            let range = (text as NSString).range(of: needle)
            try checkEdit(shell, text: &text, range: range, replacement: replacement)
        }
    }

    func testLexerRolesEscapesAndLogicalLineContinuation() throws {
        let c = "\u{FEFF}#include <stdio.h>\r\n#include \\\r\n <stdlib.h>\r\n"
            + "#define TEXT \\\r\n  \"a\\n\"\r\n// x\\\r\ncontinued comment\r\nchar c = '\\'';\r\nfloat pi = 3.14e-2f;\r\n"
        let cLexer = try XCTUnwrap(ResumableLexerSession(language: .c, content: c, revision: 0)).snapshot()
        for (lexeme, role) in [
            ("#include", SyntaxTokenRole.attribute), ("<stdio.h>", .string), ("continued comment", .comment),
            ("<stdlib.h>", .string), ("\\n", .escape), ("3.14e-2f", .number), ("char", .type),
        ] {
            XCTAssertEqual(cLexer.tokens(in: (c as NSString).range(of: lexeme)).map(\.role), [role], lexeme)
        }

        let json = "{\"emoji\": \"🙂\\u00e9\", \"ok\": true, /* comment */ \"number\": -3e-2}"
        let jsonLexer = try XCTUnwrap(ResumableLexerSession(language: .jsonc, content: json, revision: 0)).snapshot()
        for (lexeme, role) in [("\\u00e9", SyntaxTokenRole.escape), ("true", .boolean), ("/* comment */", .comment), ("-3e-2", .number)] {
            XCTAssertEqual(jsonLexer.tokens(in: (json as NSString).range(of: lexeme)).map(\.role), [role], lexeme)
        }

        let shell = "echo word#literal # comment\n echo \"$USER $(printf '🙂')\"\n"
        let shellLexer = try XCTUnwrap(ResumableLexerSession(language: .shell, content: shell, revision: 0)).snapshot()
        XCTAssertEqual(shellLexer.tokens(in: (shell as NSString).range(of: "echo")).map(\.role), [.function])
        XCTAssertTrue(shellLexer.tokens(in: (shell as NSString).range(of: "#literal")).isEmpty)
        XCTAssertEqual(shellLexer.tokens(in: (shell as NSString).range(of: "# comment")).map(\.role), [.comment])
        XCTAssertEqual(shellLexer.tokens(in: (shell as NSString).range(of: "$USER")).map(\.role), [.variable])
        XCTAssertEqual(shellLexer.tokens(in: (shell as NSString).range(of: "printf")).map(\.role), [.function])
    }

    func testCContinuationPreservesQuoteModeAndUnicodeEscapeBoundaries() throws {
        let text = "char *s = \"foo\\\\\r\n\"bar\"; char *t = \"\\🙂\";\r\n"
        let session = try XCTUnwrap(ResumableLexerSession(language: .c, content: text, revision: 0))
        let snapshot = session.snapshot()
        let source = text as NSString
        let escapedQuote = NSRange(location: source.range(of: "\"bar").location, length: 1)
        XCTAssertEqual(snapshot.tokens(in: escapedQuote).map(\.role), [.escape])
        let scalarEscape = source.range(of: "\\🙂")
        XCTAssertEqual(snapshot.tokens(in: scalarEscape), [SyntaxTokenSpan(range: scalarEscape, role: .escape)])
    }

    func testShiftedCheckpointConvergesAfterNewlineAndCRLFBoundaryEdits() throws {
        var text = String(repeating: "echo hi\r", count: 320)
        let session = try XCTUnwrap(ResumableLexerSession(language: .shell, content: text, revision: 0))
        let startOfCheckpoint = 128 * "echo hi\r".utf16.count
        let damage = try checkEdit(session, text: &text, range: NSRange(location: startOfCheckpoint, length: 0), replacement: "\n\r")
        XCTAssertLessThan(damage.length, 130 * "echo hi\r".utf16.count)
        XCTAssertLessThan(NSMaxRange(damage), text.utf16.count)
    }

    @MainActor
    func testSyntaxServicePublishesTierTwoHighlightBatch() async {
        let service = SyntaxService()
        let document = Document(content: "/*\ncomment\n*/\n", language: .c)
        let ready = expectation(description: "Lexer snapshot installed")
        service.update(document) { _ in ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        let batch = service.highlights(for: document, in: NSRange(location: 4, length: 2))
        XCTAssertEqual(batch.stage, .resumableLexer)
        XCTAssertEqual(batch.syntax.map(\.role), [.comment])
    }

    @discardableResult
    private func checkEdit(
        _ session: ResumableLexerSession, text: inout String, range: NSRange, replacement: String
    ) throws -> NSRange {
        text = (text as NSString).replacingCharacters(in: range, with: replacement)
        let edit = SyntaxEdit(oldRange: range, newRange: NSRange(location: range.location, length: replacement.utf16.count))
        let damage = try session.applyEdit(edit, content: text, revision: session.revision + 1)
        let snapshot = session.snapshot()
        let full = try XCTUnwrap(ResumableLexerSession(language: session.language, content: text,
                                                       revision: session.revision)).snapshot()
        let whole = NSRange(location: 0, length: text.utf16.count)
        XCTAssertEqual(snapshot.tokens(in: whole), full.tokens(in: whole))
        for offset in stride(from: 0, to: whole.length, by: 753) {
            let viewport = NSRange(location: offset, length: min(233, whole.length - offset))
            XCTAssertEqual(snapshot.tokens(in: viewport), full.tokens(in: viewport), "viewport at \(offset)")
        }
        return damage
    }
}
