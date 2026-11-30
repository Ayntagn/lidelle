import Foundation
import LiteEditLSP
import LiteEditSyntax
import XCTest

final class LSPModelTests: XCTestCase {
    func testSemanticTokensAccumulateColumnsAndResetOnNewLines() throws {
        let source = "中🙂func x\r\n//世界\r\n😀name(\"文\")"
        let legend = LSPSemanticTokensLegend(tokenTypes: ["string", "keyword", "variable", "comment", "function"])
        let tokens = LSPSemanticTokens(data: [
            0, 0, 3, 0, 0,
            0, 3, 4, 1, 0,
            0, 5, 1, 2, 0,
            1, 0, 4, 3, 0,
            1, 2, 4, 4, 0,
        ])

        XCTAssertEqual(try tokens.spans(in: source, legend: legend), [
            SemanticTokenSpan(range: NSRange(location: 0, length: 3), role: .string),
            SemanticTokenSpan(range: NSRange(location: 3, length: 4), role: .keyword),
            SemanticTokenSpan(range: NSRange(location: 8, length: 1), role: .variable),
            SemanticTokenSpan(range: NSRange(location: 11, length: 4), role: .comment),
            SemanticTokenSpan(range: NSRange(location: 19, length: 4), role: .function),
        ])
    }

    func testTruncatedSemanticTokenIsRejected() {
        let tokens = LSPSemanticTokens(data: [0, 0, 1, 0])
        let legend = LSPSemanticTokensLegend(tokenTypes: ["variable"])
        XCTAssertThrowsError(try tokens.spans(in: "中", legend: legend))
    }

    func testUTF16PositionsTreatUnicodeSeparatorsAndCombiningMarksAsColumns() throws {
        let source = "e\u{301}\u{2028}中\rA"
        let range = try XCTUnwrap(LSPRange(utf16Range: NSRange(location: 1, length: 3), in: source))
        XCTAssertEqual(range.start, LSPPosition(line: 0, character: 1))
        XCTAssertEqual(range.end, LSPPosition(line: 0, character: 4))
        XCTAssertEqual(try LSPTextEditApplier.apply(
            textEdits: [edit(line: 0, from: 1, to: 2, with: "")], to: source
        ), "e\u{2028}中\rA")
    }

    func testEditsUseOriginalUTF16RangesAcrossCRLF() throws {
        let edits = [
            edit(line: 1, from: 0, to: 2, with: "新"),
            edit(line: 0, from: 3, to: 4, with: "A"),
            edit(line: 2, from: 0, to: 0, with: "尾"),
            edit(line: 0, from: 1, to: 3, with: "🚀"),
        ]
        let source = "中🙂a\r\n第二行\r\n"
        XCTAssertEqual(try LSPTextEditApplier.apply(textEdits: edits, to: source), "中🚀A\r\n新行\r\n尾")
        XCTAssertEqual(try LSPTextEditApplier.apply(textEdits: [], to: source), source)
    }

    func testEditsAtTheSamePositionRetainServerOrdering() throws {
        let edits = [
            edit(line: 0, from: 1, to: 1, with: "中"),
            edit(line: 0, from: 1, to: 1, with: "🙂"),
            edit(line: 0, from: 1, to: 2, with: "C"),
        ]
        XCTAssertEqual(try LSPTextEditApplier.apply(textEdits: edits, to: "AB"), "A中🙂C")
    }

    func testEditsRejectOverlapInvalidColumnsAndSplitSurrogates() {
        let source = "A🙂B\r\n"
        let overlapping = [
            edit(line: 0, from: 0, to: 3, with: "C"),
            edit(line: 0, from: 1, to: 4, with: "D"),
        ]
        XCTAssertThrowsError(try LSPTextEditApplier.apply(textEdits: overlapping, to: source))
        XCTAssertThrowsError(try LSPTextEditApplier.apply(
            textEdits: [edit(line: 0, from: 2, to: 3, with: "")], to: source
        ))
        XCTAssertThrowsError(try LSPTextEditApplier.apply(
            textEdits: [edit(line: 0, from: 4, to: 5, with: "")], to: source
        ))
    }

    func testWorkspaceEditDecodesBothDocumentEditRepresentations() throws {
        let range = #"{"start":{"line":0,"character":1},"end":{"line":0,"character":2}}"#
        let decoder = JSONDecoder()
        let byURI = #"{"changes":{"file:///a.go":[{"range":\#(range),"newText":"中"}]}}"#
        let versioned = #"{"documentChanges":[{"textDocument":{"uri":"file:///a.go","version":7},"edits":[{"range":\#(range),"newText":"中"}]}]}"#

        for (json, version) in [(byURI, nil), (versioned, 7)] {
            let workspaceEdit = try decoder.decode(LSPWorkspaceEdit.self, from: Data(json.utf8))
            let documents = try workspaceEdit.textDocumentEdits()
            XCTAssertEqual(documents.count, 1)
            XCTAssertEqual(documents.first?.textDocument.uri, "file:///a.go")
            XCTAssertEqual(documents.first?.textDocument.version, version)
            XCTAssertEqual(documents.first?.edits, [edit(line: 0, from: 1, to: 2, with: "中")])
        }
    }

    func testFileURIEncodesReservedCharactersAndCanonicalizesSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let actual = directory.appendingPathComponent("actual", isDirectory: true)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: false)
        let file = actual.appendingPathComponent("字符 #🙂.go")
        try Data().write(to: file)
        let link = directory.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: actual)

        let throughLink = link.appendingPathComponent(file.lastPathComponent)
        let encoded = LSPFileURI.encode(throughLink)
        XCTAssertEqual(encoded, LSPFileURI.encode(file))
        XCTAssertTrue(encoded.hasPrefix("file://"))
        XCTAssertTrue(encoded.hasSuffix("%E5%AD%97%E7%AC%A6%20%23%F0%9F%99%82.go"))
        XCTAssertEqual(LSPFileURI.decode(encoded)?.path, file.resolvingSymlinksInPath().path)
        XCTAssertNil(LSPFileURI.decode("https://example.com/main.go"))
    }

    private func edit(line: Int, from start: Int, to end: Int, with text: String) -> LSPTextEdit {
        LSPTextEdit(range: LSPRange(start: LSPPosition(line: line, character: start),
                                    end: LSPPosition(line: line, character: end)), newText: text)
    }
}
