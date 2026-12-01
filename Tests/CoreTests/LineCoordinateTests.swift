import Foundation
import XCTest
@testable import LiteEditCore

final class LineCoordinateTests: XCTestCase {
    func testLargeCoordinateMapUsesEightByteRecordsWithExactOffsets() {
        let text = String(repeating: "中🙂\r\n", count: 100_000)
        var map = TextCoordinateMap(text)

        XCTAssertEqual(MemoryLayout<TextCoordinateMap.Line>.stride, 8)
        XCTAssertEqual(map.lineCount, 100_001)
        XCTAssertEqual(map.lineRange(forOneBasedLine: 99_500), NSRange(location: 497_495, length: 5))
        XCTAssertEqual(map.lfPosition(atUTF16Offset: 499_999), TextPosition(line: 99_999, utf16Column: 4))
        XCTAssertNil(map.exactPosition(atUTF16Offset: 499_997))

        let inserted = "x\r"
        let offset = 250_000
        let updated = (text as NSString).replacingCharacters(in: NSRange(location: offset, length: 0), with: inserted)
        map.update(updated, editedRange: NSRange(location: offset, length: 2), changeInLength: 2)

        XCTAssertEqual(map.lineCount, 100_002)
        XCTAssertEqual(map.lineRange(forOneBasedLine: 50_001), NSRange(location: offset, length: 2))
        XCTAssertNil(map.lfPosition(atUTF16Offset: 499_999))
        XCTAssertEqual(map.exactUTF16Offset(for: TextPosition(line: 100_001, utf16Column: 0)), 500_002)
    }

    func testGoToLineRangesUseUTF16AndIncludeCRLF() {
        let text = "中🙂\r\n\r\n👩‍💻\r\n"
        XCTAssertEqual(TextCoordinateMap(text).lineRange(forOneBasedLine: 1), NSRange(location: 0, length: 5))
        XCTAssertEqual(TextCoordinateMap(text).lineRange(forOneBasedLine: 2), NSRange(location: 5, length: 2))
        XCTAssertEqual(TextCoordinateMap(text).lineRange(forOneBasedLine: 3), NSRange(location: 7, length: 7))
        XCTAssertEqual(TextCoordinateMap(text).lineRange(forOneBasedLine: 4), NSRange(location: 14, length: 0))
        XCTAssertNil(TextCoordinateMap(text).lineRange(forOneBasedLine: 5))
    }

    func testGoToLineRangesHandleEmptyTextAndUnterminatedLastLine() {
        let empty = ""
        XCTAssertEqual(TextCoordinateMap(empty).lineRange(forOneBasedLine: 1), NSRange(location: 0, length: 0))
        XCTAssertNil(TextCoordinateMap(empty).lineRange(forOneBasedLine: 2))

        let text = "\nlast"
        XCTAssertNil(TextCoordinateMap(text).lineRange(forOneBasedLine: -1))
        XCTAssertNil(TextCoordinateMap(text).lineRange(forOneBasedLine: 0))
        XCTAssertEqual(TextCoordinateMap(text).lineRange(forOneBasedLine: 2), NSRange(location: 1, length: 4))
        XCTAssertNil(TextCoordinateMap(text).lineRange(forOneBasedLine: 3))
    }
}

extension LineCoordinateTests {
    func testUTF16PositionsRoundTripAndClampInsideGraphemesAndCRLF() {
        let map = TextCoordinateMap("中🙂e\u{301}👩‍💻\r\n終\n")
        let expected = [0, 1, 1, 3, 3, 5, 5, 5, 5, 5, 10, 10, 12, 13, 14]
        XCTAssertEqual((0...14).map(map.clampToCharacterBoundary), expected)
        XCTAssertEqual(map.clampToCharacterBoundary(-5), 0)
        XCTAssertEqual(map.clampToCharacterBoundary(100), 14)
        XCTAssertEqual(map.position(atUTF16Offset: 8), TextPosition(line: 0, utf16Column: 5))
        XCTAssertEqual(map.position(atUTF16Offset: 11), TextPosition(line: 0, utf16Column: 10))
        XCTAssertEqual(map.position(atUTF16Offset: 12), TextPosition(line: 1, utf16Column: 0))
        XCTAssertEqual(map.position(atUTF16Offset: 14), TextPosition(line: 2, utf16Column: 0))
        XCTAssertEqual(map.utf16Offset(for: TextPosition(line: 0, utf16Column: 100)), 10)
        XCTAssertEqual(map.utf16Offset(for: TextPosition(line: 0, utf16Column: 6)), 5)
        XCTAssertEqual(map.utf16Offset(forOneBasedLine: 2, column: 2), 13)
        let ui = map.uiPosition(atUTF16Offset: 13)
        XCTAssertEqual(ui.line, 2)
        XCTAssertEqual(ui.column, 2)
    }
}

extension LineCoordinateTests {
    func testIncrementalEditsReindexCRLFAndShiftLaterLines() {
        let initialText = "first\r\n中🙂\nthird\rfourth\n"
        let updatedTexts = [
            (initialText, 6, 1, ""),
            ("first\r中🙂\nthird\rfourth\n", 6, 0, "\ninserted\n"),
            ("first\r\ninserted\n中🙂\nthird\rfourth\n", 5, 14, ""),
            ("firstd\rfourth\n", 7, 7, "last"),
            ("firstd\rlast", 11, 0, "\r\n"),
        ]
        for (before, offset, length, replacement) in updatedTexts {
            let updated = (before as NSString).replacingCharacters(in: NSRange(location: offset, length: length),
                                                                    with: replacement)
            let replacementLength = replacement.utf16.count
            var incremental = TextCoordinateMap(before)
            incremental.update(updated, editedRange: NSRange(location: offset, length: replacementLength),
                               changeInLength: replacementLength - length)
            let rebuilt = TextCoordinateMap(updated)
            for position in 0...updated.utf16.count {
                XCTAssertEqual(incremental.position(atUTF16Offset: position), rebuilt.position(atUTF16Offset: position),
                               "\(before.debugDescription) edit at \(offset), position \(position)")
            }
            for line in 1...8 {
                XCTAssertEqual(incremental.lineRange(forOneBasedLine: line), rebuilt.lineRange(forOneBasedLine: line))
            }
        }
    }

    func testLFEditPointsUseRawUTF16ColumnsAcrossCRLF() {
        var map = TextCoordinateMap("中👩‍💻\r\nvar")
        XCTAssertEqual(map.lfPosition(atUTF16Offset: 7), TextPosition(line: 0, utf16Column: 7))
        XCTAssertEqual(map.lfPosition(atUTF16Offset: 8), TextPosition(line: 1, utf16Column: 0))
        map.update("中👩‍💻\rvar", editedRange: NSRange(location: 7, length: 0), changeInLength: -1)
        XCTAssertNil(map.lfPosition(atUTF16Offset: 7))
    }
}
