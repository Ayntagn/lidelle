import Foundation
import LiteEditCore
import XCTest

final class StructuredDataTests: XCTestCase {
    func testJSONPreservesLexemesAndDuplicateKeys() throws {
        let source = #" { "z":1.00, "a":9007199254740993, "z":"\uD83D\uDE03\/é🙂", "values":[{}, [] , -0.0e+12, true, null] } "#
        let expected = #"{"z":1.00,"a":9007199254740993,"z":"\uD83D\uDE03\/é🙂","values":[{},[],-0.0e+12,true,null]}"#
        XCTAssertEqual(try JSONFormatter.format(source, style: .minify), expected)
        XCTAssertEqual(try JSONFormatter.format(source, style: .prettyPrint(indent: "  ")), #"""
        {
          "z": 1.00,
          "a": 9007199254740993,
          "z": "\uD83D\uDE03\/é🙂",
          "values": [
            {},
            [],
            -0.0e+12,
            true,
            null
          ]
        }
        """#)
    }

    func testJSONRejectsInvalidGrammarWithUTF16Location() throws {
        let malformed = "{\r\n  \"🙂\": 01\r\n}"
        XCTAssertThrowsError(try JSONFormatter.format(malformed, style: .minify)) { error in
            let syntax = error as? JSONFormatter.SyntaxError
            XCTAssertEqual(syntax?.line, 2)
            XCTAssertEqual(syntax?.column, 10)
        }
        for input in ["", "[1,]", #"{"x" 1}"#, #"{"x":1,}"#, "true false", "1.", "--1", "1e+", #""\x""#, #""\u12x0""#, "\"bad\tstring\""] {
            XCTAssertThrowsError(try JSONFormatter.format(input, style: .prettyPrint(indent: "\t")), input)
        }
        XCTAssertEqual(try JSONFormatter.format(" -3E-7 \n", style: .minify), "-3E-7")
    }

    func testJSONHandlesDeepNestingAndPreservesUnicodeBytes() throws {
        let text = "{ \"key\": \"e\u{301}\" }"
        let formatted = try JSONFormatter.format(text, style: .minify)
        XCTAssertEqual(Array(formatted.utf8), Array("{\"key\":\"e\u{301}\"}".utf8))
        let nested = String(repeating: "[", count: 10_000) + "0" + String(repeating: "]", count: 10_000)
        XCTAssertEqual(try JSONFormatter.format(nested, style: .minify), nested)
    }

    func testCSVQuotedFieldsPreserveEmbeddedLineEndingsAndEmptyCells() throws {
        let result = try DelimitedTableParser.parse("\u{FEFF}name,memo,\r\nA,\"line 1\r\nline \"\"2\"\"\",\r\nB,\"\"\n\r\n", delimiter: .csv)
        XCTAssertEqual(result.rows, [["name", "memo", ""], ["A", "line 1\r\nline \"2\"", ""], ["B", ""], [""]])
        XCTAssertEqual(result.columnCount, 3)
        XCTAssertFalse(result.isTruncated)
    }

    func testTSVFileReadsAcrossChunkBoundaries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("items.tsv")
        // Split a doubled quote after the BOM probe and the first data chunk.
        let prefix = String(repeating: "abc\tdef\n", count: 8_190) + "abcdef\tdef\n"
        try (prefix + "\"123456\"\" 你好\"\tkeep\r\n").write(to: file, atomically: true, encoding: .utf8)
        let result = try DelimitedTableParser.parse(file, delimiter: .tsv)
        XCTAssertEqual(result.rows.count, 8_192)
        XCTAssertEqual(result.rows.last, ["123456\" 你好", "keep"])
        XCTAssertFalse(result.isTruncated)
    }

    func testDelimitedLimitsCapRowsColumnsAndUTF8Cells() throws {
        let limits = DelimitedTableParser.Limits(rows: 2, columns: 2, cellBytes: 4)
        let result = try DelimitedTableParser.parse("first,é🙂,extra\r\nsecond,ok\r\nthird,ignored", delimiter: .csv, limits: limits)
        XCTAssertEqual(result.rows, [["firs", "é"], ["seco", "ok"]])
        XCTAssertEqual(result.columnCount, 2)
        XCTAssertTrue(result.isTruncated)
        let exact = try DelimitedTableParser.parse("éé,x\r\na,b\r\n", delimiter: .csv, limits: limits)
        XCTAssertFalse(exact.isTruncated)
    }

    func testDelimitedTotalBudgetsDiscardIncompleteRecords() throws {
        let input = "a,b\nc,d\ne,f"
        let cells = try DelimitedTableParser.parse(input, delimiter: .csv, limits: .init(totalCells: 3))
        XCTAssertEqual(cells.rows, [["a", "b"]])
        XCTAssertTrue(cells.isTruncated)
        let bytes = try DelimitedTableParser.parse(input, delimiter: .csv, limits: .init(inputBytes: 6))
        XCTAssertEqual(bytes.rows, [["a", "b"]])
        XCTAssertTrue(bytes.isTruncated)
    }

    func testDelimitedReportsMalformedQuoting() {
        for input in ["a,\"unterminated", "a,b\"c", "\"quoted\"x,b"] {
            XCTAssertThrowsError(try DelimitedTableParser.parse(input, delimiter: .csv), input)
        }
    }
}
