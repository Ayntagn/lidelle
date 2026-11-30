@testable import LiteEditPluginAPI
import LiteEditWorkspaceUI
import LiteEditGit
import XCTest

final class N6ChangedFileReviewTests: XCTestCase {
    @MainActor
    func testReviewFiltersAndNavigatesEachPathOnce() async throws {
        func section(_ path: String, staged: Bool) throws -> DiffSection {
            let diff = try XCTUnwrap(GitDiff.parse("""
                diff --git a/\(path) b/\(path)
                --- a/\(path)
                +++ b/\(path)
                @@ -1 +1 @@
                -before
                +after

                """).first)
            return .init(file: diff.presentation, staged: staged)
        }
        let viewer = DiffViewerViewController()
        viewer.setSelection(title: "Changes", scope: "", allowsReview: true)
        viewer.show(sections: [
            try section("a", staged: true), try section("c", staged: true),
            try section("a", staged: false), try section("b", staged: false),
        ])
        await viewer.waitForRender()
        XCTAssertEqual(viewer.changedFilePaths, ["a", "b", "c"])
        XCTAssertEqual(viewer.navigateChangedFile(forward: true), "a")
        XCTAssertEqual(viewer.navigateChangedFile(forward: true), "b")
        XCTAssertEqual(viewer.navigateChangedFile(forward: false), "a")
        XCTAssertEqual(viewer.navigateChangedFile(forward: false), "c")
        viewer.setReviewFilter(.staged)
        await viewer.waitForRender()
        XCTAssertEqual(viewer.changedFilePaths, ["a", "c"])
        viewer.setReviewFilter(.unstaged)
        await viewer.waitForRender()
        XCTAssertEqual(viewer.changedFilePaths, ["a", "b"])
        XCTAssertEqual(viewer.navigateChangedFile(forward: false), "b")
    }
}
