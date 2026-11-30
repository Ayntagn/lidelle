import Foundation
import XCTest
@testable import LiteEditCore

final class EditorConfigTests: TemporaryDirectoryTestCase {
    func testPrecedenceRootUnsetAndSectionGlobs() throws {
        try write("[*]\nindent_style = tab\ninsert_final_newline = true", in: directory)
        let project = try subdirectory("project", in: directory)
        let nested = try subdirectory("Sources/Deep", in: project)
        try write("""
            root = true
            [*]
            indent_style = space
            indent_size = 4
            trim_trailing_whitespace = true
            [Sources/**/file[ab][0-9].{swift,c}]
            indent_size = 2
            end_of_line = crlf
            """, in: project)
        try write("[*.swift]\nindent_size = tab\ntab_width = 8\ntrim_trailing_whitespace = unset", in: nested)

        let resolver = EditorConfigResolver()
        let swift = resolver.settings(for: nested.appendingPathComponent("filea1.swift"))
        XCTAssertEqual(swift.indentStyle, .space)
        XCTAssertEqual(swift.indentSize, 8)
        XCTAssertEqual(swift.tabWidth, 8)
        XCTAssertEqual(swift.endOfLine, .crlf)
        XCTAssertNil(swift.trimTrailingWhitespace)
        XCTAssertNil(swift.insertFinalNewline)
        XCTAssertEqual(swift.sourceFiles.count, 2)

        let direct = resolver.settings(for: project.appendingPathComponent("Sources/fileb2.c"))
        XCTAssertEqual(direct.indentSize, 2)
        XCTAssertEqual(direct.tabWidth, 2)
        XCTAssertEqual(direct.trimTrailingWhitespace, true)
        let outside = resolver.settings(for: nested.appendingPathComponent("filez2.c"))
        XCTAssertEqual(outside.indentSize, 4)
        XCTAssertNil(outside.endOfLine)
    }

    func testResolverRechecksModifiedAddedAndRemovedConfigFiles() throws {
        let project = try subdirectory("project", in: directory)
        let file = project.appendingPathComponent("source.c")
        try write("root = true\n[*]\nindent_size = 2", in: directory)
        let resolver = EditorConfigResolver()
        XCTAssertEqual(resolver.settings(for: file).indentSize, 2)
        try write("[*.c]\nindent_size = 12", in: project)
        XCTAssertEqual(resolver.settings(for: file).indentSize, 12)
        try write("[*.c]\nindent_size =  3", in: project)
        let config = project.appendingPathComponent(".editorconfig")
        resolver.invalidate(changedAt: config)
        XCTAssertEqual(resolver.settings(for: file).indentSize, 3)
        try FileManager.default.removeItem(at: config)
        XCTAssertEqual(resolver.settings(for: file).indentSize, 2)
    }

    func testSaveAppliesDestinationPolicyAndCommitsExactBytes() throws {
        let url = directory.appendingPathComponent("destination.c")
        try write("""
            root = true
            [*.c]
            end_of_line = crlf
            trim_trailing_whitespace = true
            insert_final_newline = true
            """, in: directory)
        var document = Document(content: "中🙂 \t\r\nnext \nlast \t")
        try document.save(to: url)

        XCTAssertEqual(try Data(contentsOf: url), Data("中🙂\r\nnext\r\nlast\r\n".utf8))
        XCTAssertEqual(document.content, "中🙂\r\nnext\r\nlast\r\n")
        XCTAssertEqual(document.savedContent, document.content)
        XCTAssertEqual(document.revision, 1)
        XCTAssertFalse(document.isModified)
    }

    func testSaveRetainsExistingLineEndingWhenAddingFinalNewline() throws {
        try write("root = true\n[*]\ninsert_final_newline = true", in: directory)
        var document = Document(content: "first\rlast")
        try document.save(to: directory.appendingPathComponent("document"))
        XCTAssertEqual(document.content, "first\rlast\r")
        var empty = Document()
        try empty.save(to: directory.appendingPathComponent("empty"))
        XCTAssertEqual(empty.content, "")
    }

    func testFormatterReceivesIndentSettingsAndNormalizesOutput() async throws {
        try write("""
            root = true
            [*.json]
            indent_style = space
            indent_size = 3
            end_of_line = crlf
            trim_trailing_whitespace = true
            insert_final_newline = true
            """, in: directory)
        let formatter = directory.appendingPathComponent("formatter")
        try """
            #!/bin/sh
            test "$1" = --no-use-tabs && test "$2" = --tab-width && test "$3" = 3 || exit 12
            test "$4" = --end-of-line && test "$5" = crlf || exit 13
            /bin/cat >/dev/null
            printf '{"中文":4}  '
            """.write(to: formatter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: formatter.path)
        let document = Document(fileURL: directory.appendingPathComponent("test.json"), content: "{}")
        let output = try await ExternalFormatterService().format(document, workspace: directory, overrides: [.prettier: formatter.path])
        XCTAssertEqual(Data(output.utf8), Data("{\"中文\":4}\r\n".utf8))
    }

    private func write(_ contents: String, in directory: URL) throws {
        try contents.write(to: directory.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)
    }

    private func subdirectory(_ path: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
