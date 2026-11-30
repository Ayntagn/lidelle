import Foundation
import LiteEditCore
import XCTest

final class ReviewSnapshotTests: XCTestCase {
    func testFullFileAtByteCapKeepsExactText() throws {
        let text = String(repeating: "é", count: ReviewSnapshot.byteLimit / 2)
        let snapshot = try ReviewSnapshot.load(file(text), targetLine: 0)
        XCTAssertFalse(snapshot.isExcerpt)
        XCTAssertEqual(snapshot.firstLine, 1)
        XCTAssertEqual(snapshot.text, text)
    }

    func testLargeCRLFFileKeepsTargetAndOriginalLineNumbers() throws {
        let lines = (0..<8_000).map { "line=\($0) 原🙂 " + String(repeating: "x", count: 34) }
        let snapshot = try ReviewSnapshot.load(file(lines.joined(separator: "\r\n")), targetLine: 5_000)
        XCTAssertTrue(snapshot.isExcerpt)
        XCTAssertLessThanOrEqual(snapshot.text.utf8.count, ReviewSnapshot.byteLimit)
        XCTAssertEqual(snapshot.firstLine, 4_977)
        let map = TextCoordinateMap(lspText: snapshot.text)
        let offset = map.utf16Offset(for: .init(line: 5_000 - snapshot.firstLine + 1, utf16Column: 0))
        XCTAssertTrue((snapshot.text as NSString).substring(from: offset).hasPrefix(lines[5_000]))
    }

    func testLongLineDoesNotExceedCapOrCutUTF8Scalar() throws {
        let line = "final: " + String(repeating: "🙂", count: ReviewSnapshot.byteLimit)
        let snapshot = try ReviewSnapshot.load(file("line1\rline2\r" + line), targetLine: 2)
        XCTAssertTrue(snapshot.isExcerpt)
        XCTAssertLessThanOrEqual(snapshot.text.utf8.count, ReviewSnapshot.byteLimit)
        XCTAssertTrue(snapshot.text.hasPrefix("line1\rline2\rfinal: 🙂"))
        XCTAssertFalse(snapshot.text.contains("�"))
    }

    func testPastEndFallsBackToTheLastLines() throws {
        let text = String(repeating: "early\r\n", count: 40_000) + "last line"
        let snapshot = try ReviewSnapshot.load(file(text), targetLine: 50_000)
        XCTAssertTrue(snapshot.isExcerpt)
        XCTAssertTrue(snapshot.text.hasSuffix("last line"))
        XCTAssertEqual(snapshot.firstLine, 39_977)
    }

    private func file(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try text.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}
