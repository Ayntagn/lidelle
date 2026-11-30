import Foundation
import XCTest
import LiteEditCore

final class WorkspaceSearchServiceTests: TemporaryDirectoryTestCase {
    private let service = WorkspaceSearchService()

    func testLiteralSearchReturnsFullLinesAndUTF16RangesInPathOrder() async throws {
        try write("needle\n", to: "z.txt")
        let url = try write("\u{FEFF}🪶 NeEdLe needle\r\nother\rneedle  \u{2028}more", to: "a.txt")

        let files = try await service.search(root: directory, query: "needle")

        XCTAssertEqual(files.map(\.relativePath), ["a.txt", "z.txt"])
        XCTAssertEqual(files.first?.fileURL.standardizedFileURL, url.standardizedFileURL)
        XCTAssertEqual(files.first?.matches, [
            WorkspaceSearchLineMatch(
                lineNumber: 1, preview: "🪶 NeEdLe needle",
                ranges: [NSRange(location: 3, length: 6), NSRange(location: 10, length: 6)]
            ),
            WorkspaceSearchLineMatch(
                lineNumber: 3, preview: "needle  ", ranges: [NSRange(location: 0, length: 6)]
            ),
        ])
    }

    func testCaseSensitiveLiteralAndRegexModes() async throws {
        try write("a.b A.B\na7b A8B\n", to: "example.txt")

        let literal = try await service.search(root: directory, query: "a.b", caseSensitive: true)
        let regex = try await service.search(root: directory, query: #"a\db"#, useRegex: true)
        let sensitiveRegex = try await service.search(root: directory, query: #"a\db"#, caseSensitive: true, useRegex: true)
        let emptyLine = try await service.search(root: directory, query: "^$", useRegex: true)

        XCTAssertEqual(literal.first?.matches.first?.ranges, [NSRange(location: 0, length: 3)])
        XCTAssertEqual(regex.first?.matches.first?.lineNumber, 2)
        XCTAssertEqual(regex.first?.matches.first?.ranges, [NSRange(location: 0, length: 3), NSRange(location: 4, length: 3)])
        XCTAssertEqual(sensitiveRegex.first?.matches.first?.ranges, [NSRange(location: 0, length: 3)])
        XCTAssertEqual(emptyLine.first?.matches, [
            WorkspaceSearchLineMatch(lineNumber: 3, preview: "", ranges: [NSRange(location: 0, length: 0)]),
        ])
        let noQuery = try await service.search(root: directory, query: "", useRegex: true)
        XCTAssertTrue(noQuery.isEmpty)

        do {
            _ = try await service.search(root: directory, query: "[", useRegex: true)
            XCTFail("An invalid regular expression must throw")
        } catch is CancellationError {
            XCTFail("Expected a regular expression error")
        } catch {}
    }

    func testGitignorePatternsUseDirectoryScopeAndLastMatchingRule() async throws {
        try write("""
            # An actual comment
            *.log
            !keep.log
            /root-only.txt
            generated/
            !generated/keep.txt
            docs/**/draft?.txt
            assets/[ab].txt
            escaped\\ space.txt
            \\#notes.txt
            \\!notes.txt
            trailing.txt\u{20}\u{20}\u{20}
            """, to: ".gitignore")
        try write("""
            !local.log
            /only-here.txt
            keep.log
            """, to: "nested/.gitignore")

        for path in [
            "keep.log", "debug.log", "root-only.txt", "another/root-only.txt", "generated/keep.txt",
            "docs/draft1.txt", "docs/a/b/draft2.txt", "docs/draft12.txt", "assets/a.txt", "assets/c.txt",
            "nested/local.log", "nested/keep.log", "nested/only-here.txt", "nested/deeper/only-here.txt",
            "nested/deeper/local.log", "other/local.log", "escaped space.txt", "#notes.txt", "!notes.txt",
            "trailing.txt", "other/generated.txt",
        ] {
            try write("needle", to: path)
        }
        try write("needle", to: "other/generated")

        let files = try await service.search(root: directory, query: "needle")

        XCTAssertEqual(files.map(\.relativePath), [
            "another/root-only.txt", "assets/c.txt", "docs/draft12.txt", "keep.log",
            "nested/deeper/local.log", "nested/deeper/only-here.txt", "nested/local.log", "other/generated",
            "other/generated.txt",
        ])
    }

    func testIgnoresCommonExcludedPathsBinaryFilesAndSymbolicLinks() async throws {
        for path in [".git/secret", ".build/output", "node_modules/dependency", "nested/.DS_Store"] {
            try write("needle", to: path)
        }
        try write("needle", to: "included.txt")
        try write("needle", to: ".env.example")
        try (Data([0x00]) + Data("needle".utf8)).write(to: directory.appendingPathComponent("binary"))
        try (Data([0xff]) + Data("needle".utf8)).write(to: directory.appendingPathComponent("invalid-utf8"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("file-link"),
                                                   withDestinationURL: directory.appendingPathComponent("included.txt"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("directory-link"),
                                                   withDestinationURL: directory)

        let files = try await service.search(root: directory, query: "needle")

        XCTAssertEqual(files.map(\.relativePath), [".env.example", "included.txt"])
    }

    func testSearchObservesAnAlreadyCancelledCaller() async throws {
        try write("needle", to: "example.txt")
        let root = try XCTUnwrap(directory)
        let service = self.service
        let search = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.search(root: root, query: "needle")
        }

        do {
            _ = try await search.value
            XCTFail("A cancelled search must throw")
        } catch is CancellationError {}
    }

    @discardableResult
    private func write(_ content: String, to relativePath: String) throws -> URL {
        let url = directory.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
