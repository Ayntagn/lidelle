import Foundation
import XCTest
@testable import LiteEditCore

final class DocumentTests: TemporaryDirectoryTestCase {
    func testUTF8CRLFRoundTripPreservesBytes() throws {
        let text = "中文🙂\r\ne\u{301} 👩‍💻\r\n\r\nlast"
        let bytes = Data(text.utf8)
        let source = directory.appendingPathComponent("sample.GO")
        let destination = directory.appendingPathComponent("copy.swift")
        try bytes.write(to: source)

        var document = try Document.open(url: source)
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
        document.updateContent(document.content + appended)
        XCTAssertTrue(document.isModified)
        try document.save()
        XCTAssertFalse(document.isModified)
        XCTAssertEqual(try Data(contentsOf: destination), bytes + Data(appended.utf8))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testModifiedStateTracksRevertAndLatestSave() throws {
        var document = Document(content: "original")
        XCTAssertEqual(document.displayName, "Untitled")
        XCTAssertFalse(document.isModified)

        document.updateContent("changed")
        XCTAssertTrue(document.isModified)
        XCTAssertEqual(document.title, "Untitled •")
        try document.save()
        XCTAssertTrue(document.isModified, "An untitled document needs a destination")

        document.updateContent("original")
        XCTAssertFalse(document.isModified)

        document.updateContent("new snapshot")
        try document.save(to: directory.appendingPathComponent("notes.txt"))
        XCTAssertFalse(document.isModified)
        document.updateContent("original")
        XCTAssertTrue(document.isModified)
    }

    func testFailedSaveKeepsDocumentModified() throws {
        let file = directory.appendingPathComponent("missing", isDirectory: true)
            .appendingPathComponent("notes.txt")
        var document = Document(fileURL: file)
        document.updateContent("unsaved")

        XCTAssertThrowsError(try document.save())
        XCTAssertTrue(document.isModified)
        XCTAssertEqual(document.content, "unsaved")
    }

    func testFailedSaveAsPreservesOriginalFileAndLanguage() throws {
        let original = directory.appendingPathComponent("original.go")
        try "saved".write(to: original, atomically: true, encoding: .utf8)
        var document = try Document.open(url: original)
        document.updateContent("unsaved")
        let destination = directory.appendingPathComponent("missing/new.swift")

        XCTAssertThrowsError(try document.save(to: destination))
        XCTAssertEqual(document.fileURL, original)
        XCTAssertEqual(document.language, .go)
        XCTAssertEqual(document.content, "unsaved")
        XCTAssertTrue(document.isModified)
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
        XCTAssertEqual(document.revision, 0)
        XCTAssertEqual(document.savedContent, "")
        XCTAssertFalse(document.isModified)
    }

    func testLanguageDetectionUsesCaseInsensitiveExtensionsAndAliases() {
        let cases: [(String, DocumentLanguage)] = [
            ("main.GO", .go), ("Package.swift", .swift), ("notes.MarkDown", .markdown),
            ("data.JSON", .json), ("main.rs", .rust), ("tool.pyw", .python),
            ("module.cjs", .javascript), ("view.tsx", .typescript), ("index.htm", .html),
            ("style.scss", .scss), ("header.h", .c), ("header.HXX", .cpp),
            ("Main.java", .java), ("tasks.rb", .ruby), ("setup.zsh", .shell),
            ("Info.plist", .xml), ("settings.yml", .yaml), ("query.sql", .sql),
            ("config.toml", .toml), ("Makefile", .makefile), ("code.unknown", .plainText),
        ]
        for (name, expected) in cases {
            XCTAssertEqual(DocumentLanguage.detect(for: directory.appendingPathComponent(name)), expected, name)
        }
    }
}
