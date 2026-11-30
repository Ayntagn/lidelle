import LiteEditCore
import XCTest

final class DiskComparisonTests: XCTestCase {
    func testComparisonShowsMissingFinalNewlineOnTheCorrectSide() async throws {
        let files = try await DiskComparison.diff(disk: "same\r\nbefore\r\n", local: "same\r\nafter")
        let file = try XCTUnwrap(files.first)
        let hunk = try XCTUnwrap(file.hunks.first)

        XCTAssertEqual(file.oldPath, "disk")
        XCTAssertEqual(file.newPath, "local")
        XCTAssertEqual(hunk.lines.map(\.kind), [.context, .deletion, .addition, .noNewline])
        XCTAssertEqual(hunk.lines.prefix(3).map(\.text), ["same", "before", "after"])
        XCTAssertEqual(hunk.sideBySideRows.last?.right?.kind, .noNewline)
        XCTAssertNil(hunk.sideBySideRows.last?.left)
    }

    func testDistantChangesHaveIndependentContextAndCoordinates() async throws {
        let files = try await DiskComparison.diff(
            disk: "delete\n1\n2\n3\n4\n5\n6\n7\n8\n9\n",
            local: "1\n2\n3\n4\n5\n6\n7\n8\n9\nadd\n"
        )
        let hunks = try XCTUnwrap(files.first).hunks

        XCTAssertEqual(hunks.map(\.oldStart), [1, 8])
        XCTAssertEqual(hunks.map(\.oldCount), [4, 3])
        XCTAssertEqual(hunks.map(\.newStart), [1, 7])
        XCTAssertEqual(hunks.map(\.newCount), [3, 4])
        XCTAssertEqual(hunks.first?.lines.first?.oldLineNumber, 1)
        XCTAssertEqual(hunks.last?.lines.last?.newLineNumber, 10)
    }

    func testComparisonDistinguishesAnEmptyFileFromAnEmptyLine() async throws {
        let identical = try await DiskComparison.diff(disk: "", local: "")
        let files = try await DiskComparison.diff(disk: "", local: "\n")
        let hunk = try XCTUnwrap(files.first?.hunks.first)

        XCTAssertTrue(identical.isEmpty)
        XCTAssertEqual(hunk.oldStart, 0)
        XCTAssertEqual(hunk.oldCount, 0)
        XCTAssertEqual(hunk.newStart, 1)
        XCTAssertEqual(hunk.lines.map(\.kind), [.addition])
        XCTAssertEqual(hunk.lines.first?.text, "")
    }

    func testDistantEditsInLargeFilePreserveTheUnchangedMiddle() async throws {
        let middle = String(repeating: "unchanged\n", count: 10_000)
        let files = try await DiskComparison.diff(disk: "delete\n" + middle, local: middle + "add\n")
        let hunks = try XCTUnwrap(files.first).hunks

        XCTAssertEqual(hunks.map(\.oldStart), [1, 9_999])
        XCTAssertEqual(hunks.map(\.newStart), [1, 9_998])
        XCTAssertEqual(hunks.count, 2)
        XCTAssertEqual(hunks.flatMap(\.lines).filter { $0.kind == .deletion }.map(\.text), ["delete"])
        XCTAssertEqual(hunks.flatMap(\.lines).filter { $0.kind == .addition }.map(\.text), ["add"])
    }
}
