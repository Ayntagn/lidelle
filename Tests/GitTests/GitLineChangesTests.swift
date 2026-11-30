import LiteEditGit
import XCTest

final class GitLineChangesTests: XCTestCase {
    func testRenamedFileUsesNewCoordinatesAndDeletionAnchors() throws {
        let diff = try XCTUnwrap(GitDiff.parse("""
        diff --git a/old b/new
        rename from old
        rename to new
        --- a/old
        +++ b/new
        @@ -1 +0,0 @@
        -first
        @@ -3 +2,2 @@
        -old
        +changed
        +added
        @@ -5 +4,0 @@
        -last
        """).first)
        XCTAssertEqual(diff.newPath, "new")
        XCTAssertEqual(diff.lineChanges, [
            .init(line: 1, endLine: 1, kind: .deleted),
            .init(line: 2, endLine: 2, kind: .modified),
            .init(line: 3, endLine: 3, kind: .added),
            .init(line: 4, endLine: 4, kind: .deleted),
        ])
    }

    func testLiveCRLFChangeLeavesUnchangedLinesAlone() {
        XCTAssertEqual(GitLineChangeMarker.liveChanges(from: "a\r\nb\r\nc\r\nd\r\n", to: "x\r\nb\r\nc\r\ny\r\nz\r\n"), [
            .init(line: 1, endLine: 1, kind: .modified),
            .init(line: 4, endLine: 4, kind: .modified),
            .init(line: 5, endLine: 5, kind: .added),
        ])
        XCTAssertEqual(GitLineChangeMarker.liveChanges(from: "a\nb", to: "a"), [
            .init(line: 1, endLine: 1, kind: .modified),
            .init(line: 1, endLine: 1, kind: .deleted),
        ])
    }
}
