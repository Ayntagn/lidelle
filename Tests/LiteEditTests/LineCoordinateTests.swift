import Foundation
import XCTest
@testable import LiteEdit

final class LineCoordinateTests: XCTestCase {
    func testGoToLineRangesUseUTF16AndIncludeCRLF() {
        let text = "中🙂\r\n\r\n👩‍💻\r\n" as NSString
        XCTAssertEqual(EditorViewController.lineRange(in: text, line: 1), NSRange(location: 0, length: 5))
        XCTAssertEqual(EditorViewController.lineRange(in: text, line: 2), NSRange(location: 5, length: 2))
        XCTAssertEqual(EditorViewController.lineRange(in: text, line: 3), NSRange(location: 7, length: 7))
        XCTAssertEqual(EditorViewController.lineRange(in: text, line: 4), NSRange(location: 14, length: 0))
        XCTAssertNil(EditorViewController.lineRange(in: text, line: 5))
    }

    func testGoToLineRangesHandleEmptyTextAndUnterminatedLastLine() {
        let empty = "" as NSString
        XCTAssertEqual(EditorViewController.lineRange(in: empty, line: 1), NSRange(location: 0, length: 0))
        XCTAssertNil(EditorViewController.lineRange(in: empty, line: 2))

        let text = "\nlast" as NSString
        XCTAssertNil(EditorViewController.lineRange(in: text, line: -1))
        XCTAssertNil(EditorViewController.lineRange(in: text, line: 0))
        XCTAssertEqual(EditorViewController.lineRange(in: text, line: 2), NSRange(location: 1, length: 4))
        XCTAssertNil(EditorViewController.lineRange(in: text, line: 3))
    }
}
