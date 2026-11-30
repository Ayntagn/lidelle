import Foundation
import XCTest
@testable import LiteEdit

final class DocumentTests: TemporaryDirectoryTestCase {
    func testUTF8CRLFRoundTripPreservesBytes() throws {
        let text = "中文🙂\r\ne\u{301} 👩‍💻\r\n\r\nlast"
        let bytes = Data(text.utf8)
        let source = directory.appendingPathComponent("sample.GO")
        let destination = directory.appendingPathComponent("copy.swift")
        try bytes.write(to: source)

        let document = try Document.open(url: source)
        XCTAssertEqual(document.fileURL, source)
        XCTAssertEqual(document.displayName, "sample.GO")
        XCTAssertEqual(document.language, .go)
        XCTAssertEqual(Data(document.content.utf8), bytes)
        XCTAssertFalse(document.isModified)

        try document.save(to: destination)
        XCTAssertEqual(document.fileURL, destination)
        XCTAssertEqual(document.displayName, "copy.swift")
        XCTAssertEqual(document.language, .swift)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)

        let appended = "\r\n終🇸🇬\r\n"
        document.content += appended
        document.markModified()
        XCTAssertTrue(document.isModified)
        try document.save()
        XCTAssertFalse(document.isModified)
        XCTAssertEqual(try Data(contentsOf: destination), bytes + Data(appended.utf8))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testModifiedStateTracksRevertAndLatestSave() throws {
        let document = Document(content: "original")
        XCTAssertEqual(document.displayName, "Untitled")
        XCTAssertFalse(document.isModified)

        document.content = "changed"
        document.markModified()
        XCTAssertTrue(document.isModified)
        XCTAssertEqual(document.title, "Untitled •")
        try document.save()
        XCTAssertTrue(document.isModified, "An untitled document needs a destination")

        document.content = "original"
        document.markModified()
        XCTAssertFalse(document.isModified)

        document.content = "new snapshot"
        document.markModified()
        try document.save(to: directory.appendingPathComponent("notes.txt"))
        XCTAssertFalse(document.isModified)
        document.content = "original"
        document.markModified()
        XCTAssertTrue(document.isModified)
    }

    func testFailedSaveKeepsDocumentModified() throws {
        let file = directory.appendingPathComponent("missing", isDirectory: true)
            .appendingPathComponent("notes.txt")
        let document = Document(fileURL: file)
        document.content = "unsaved"
        document.markModified()

        XCTAssertThrowsError(try document.save())
        XCTAssertTrue(document.isModified)
        XCTAssertEqual(document.content, "unsaved")
    }

    func testOpenRejectsMissingFileAndInvalidUTF8() throws {
        let file = directory.appendingPathComponent("invalid.txt")
        XCTAssertThrowsError(try Document.open(url: file))

        try Data([0xC3, 0x28, 0xFF]).write(to: file)
        XCTAssertThrowsError(try Document.open(url: file))
    }

    func testOpenEmptyFile() throws {
        let file = directory.appendingPathComponent("empty")
        try Data().write(to: file)

        let document = try Document.open(url: file)
        XCTAssertEqual(document.content, "")
        XCTAssertEqual(document.language, .plainText)
        XCTAssertEqual(document.cursorPosition, 0)
        XCTAssertEqual(document.scrollOffset, .zero)
        XCTAssertNil(document.cachedTextStorage)
        XCTAssertFalse(document.isModified)
    }

    func testLanguageDetectionUsesCaseInsensitiveExtensionsAndAliases() {
        let cases: [(String, Document.Language)] = [
            ("main.GO", .go), ("Package.swift", .swift), ("notes.MarkDown", .markdown),
            ("data.JSON", .json), ("main.rs", .rust), ("tool.pyw", .python),
            ("module.cjs", .javascript), ("view.tsx", .typescript), ("index.htm", .html),
            ("style.scss", .css), ("header.h", .c), ("header.HXX", .cpp),
            ("Main.java", .java), ("tasks.rb", .ruby), ("setup.zsh", .shell),
            ("Info.plist", .xml), ("settings.yml", .yaml), ("query.sql", .sql),
            ("config.toml", .toml), ("Makefile", .plainText), ("code.unknown", .plainText),
        ]
        for (name, expected) in cases {
            XCTAssertEqual(Document.detectLanguage(for: directory.appendingPathComponent(name)), expected, name)
        }
    }
}
