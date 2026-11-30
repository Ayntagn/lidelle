import Foundation
import XCTest
@testable import LiteEditCore

final class LanguageDetectorTests: TemporaryDirectoryTestCase {
    func testManualFilenameExtensionModelineShebangPrecedence() throws {
        let source = "\u{FEFF}#!/usr/bin/env -S python3 -u\r\n# vim: set ft=sh:\r\nprint('hi')\r\n"
        let makefile = directory.appendingPathComponent("GNUmakefile")
        XCTAssertEqual(Document(fileURL: makefile, content: source).languageSource, .filename)
        XCTAssertEqual(Document(fileURL: makefile, content: source).language, .makefile)
        let jsonc = directory.appendingPathComponent("settings.JSONC")
        XCTAssertEqual(Document(fileURL: jsonc, content: source).languageSource, .extension)
        XCTAssertEqual(Document(fileURL: jsonc, content: source).language, .jsonc)

        let contents = directory.appendingPathComponent("script")
        var document = Document(fileURL: contents, content: source, language: .ruby)
        XCTAssertEqual(document.languageSource, .manual)
        XCTAssertTrue(document.setLanguage(nil))
        XCTAssertEqual(document.languageSource, .modeline)
        XCTAssertEqual(document.language, .shell)

        try document.save(to: directory.appendingPathComponent("code.swift"))
        XCTAssertEqual(document.language, .swift)
        XCTAssertEqual(document.languageSource, .extension)
    }

    func testShebangUsesInterpreterAndNeverScansItsArgumentsForNames() {
        let cases: [(String, DocumentLanguage)] = [
            ("\u{FEFF}#!/usr/bin/env -S python3 -u\r\n", .python),
            ("#!/usr/bin/env FOO=python3 -S bash --norc\n", .shell),
            ("#!/bin/bash\n", .shell), ("#!/usr/bin/env sh\n", .shell),
            ("#!/usr/bin/env -i -u PYTHONPATH node\n", .javascript),
            ("#!/bin/other --label=python3\n", .plainText),
            ("#!/usr/bin/env something node\n", .plainText),
        ]
        for (source, expected) in cases {
            let document = Document(content: source)
            XCTAssertEqual(document.language, expected, source)
            XCTAssertEqual(document.languageSource, expected == .plainText ? .fallback : .shebang, source)
        }
    }

    func testModelinesAreAllowlistedAndRestrictedToFileEdges() {
        let middle = String(repeating: "plain text\n", count: 8)
        XCTAssertEqual(Document(content: middle + "# vim: ft=python\n" + middle).language, .plainText)
        XCTAssertEqual(Document(content: "# -*- mode: rando -*-\n" + middle).language, .plainText)
        XCTAssertEqual(Document(content: middle + "# -*- mode: python -*-\n").language, .python)
        let marked = String(repeating: "🧪", count: 10_000) + "\r\n# vim: set filetype=go:\r\n"
        XCTAssertEqual(Document(content: marked).language, .go)
    }

    func testWeakContentGuessesAreBoundedAndCannotRunFormatter() async throws {
        let fixtures: [(String, DocumentLanguage)] = [
            ("{\"a\":[1,true]}", .json),
            ("--- a/a\n+++ b/a\n@@ -1 +1 @@\n-hi\n+hello", .diff),
            ("<!DOCTYPE html>\n<html></html>", .html),
            ("<?xml version=\"1.0\"?><root/>", .xml),
            ("if [ -f foo ]; then\n  printf '%s' hi\nfi\n", .shell),
            ("package test\n\nfunc main() {}\n", .go),
        ]
        for (source, expected) in fixtures {
            let document = Document(content: source)
            XCTAssertEqual(document.language, expected, source)
            XCTAssertEqual(document.languageSource, .content)
            XCTAssertFalse(document.allowsLanguageAutomation)
        }
        XCTAssertEqual(Document(content: String(repeating: " ", count: 4_096) + "{\"a\":1}").language, .plainText)
        XCTAssertEqual(Document(content: "{\"a\":missing}").language, .plainText)

        let document = Document(content: "{\"a\":1}")
        do {
            _ = try await ExternalFormatterService().format(document, workspace: nil, overrides: [.prettier: "/bin/cat"])
            XCTFail("External formatter ran on a content guess")
        } catch ExternalFormatterService.Failure.unavailable {}
    }

    @MainActor
    func testStreamingLocksAtSignalBudgetOrEOF() {
        let store = DocumentStore(events: EventBus())
        let signal = store.newDocument(streaming: true).id
        store.updateStreamingContent(id: signal, content: "#!/usr/bin/env python3")
        XCTAssertEqual(store.document(id: signal)?.language, .plainText)
        store.updateStreamingContent(id: signal, content: "#!/usr/bin/env python3\n")
        XCTAssertEqual(store.document(id: signal)?.languageSource, .shebang)
        store.updateStreamingContent(id: signal, content: "#!/usr/bin/env python3\n# vim: ft=sh\n")
        XCTAssertEqual(store.document(id: signal)?.language, .python)

        let budget = store.newDocument(streaming: true).id
        let prefix = String(repeating: "🧪", count: 1024)
        store.updateStreamingContent(id: budget, content: prefix)
        store.updateStreamingContent(id: budget, content: prefix + "\n# vim: ft=sh\n")
        XCTAssertEqual(store.document(id: budget)?.language, .plainText)

        let eof = store.newDocument(streaming: true).id
        store.updateStreamingContent(id: eof, content: "#!/usr/bin/env node")
        store.finishStreaming(id: eof, truncated: false)
        XCTAssertEqual(store.document(id: eof)?.language, .javascript)
        XCTAssertEqual(store.document(id: eof)?.languageSource, .shebang)
    }
}

extension LanguageDetectorTests {
    func testTierTwoExtensionsFilenamesShebangsAndAliases() {
        let fixtures: [(String, DocumentLanguage)] = [
            ("a.c", .c), ("a.cxx", .cpp), ("a.mm", .objectiveC), ("a.java", .java), ("a.kts", .kotlin),
            ("a.cs", .csharp), ("a.zig", .zig), ("a.jsx", .javascript), ("a.ru", .ruby), ("a.lua", .lua),
            ("a.bash", .shell), ("Containerfile.dev", .dockerfile), ("GNUmakefile", .makefile),
            ("CMakeLists.txt", .cmake), ("a.patch", .diff), ("a.json", .json), ("a.jsonc", .jsonc),
            ("a.yml", .yaml), ("a.toml", .toml), ("a.sql", .sql), ("a.proto", .protobuf),
            ("a.graphqls", .graphql), ("a.ini", .ini), ("a.tfvars", .hcl), ("nginx.conf", .nginx),
            ("a.htm", .html), ("a.css", .css), ("a.scss", .scss), ("a.svg", .xml), ("a.mdx", .markdown),
            ("a.mts", .typescript), ("a.cts", .typescript),
        ]
        for (name, expected) in fixtures {
            XCTAssertEqual(DocumentLanguage.detect(for: directory.appendingPathComponent(name)), expected, name)
        }
        let hints: [(String, DocumentLanguage)] = [("ts", .typescript), (" JS ", .javascript), ("py", .python),
            ("sh", .shell), ("cpp", .cpp), ("objc", .objectiveC), ("c#", .csharp), ("gql", .graphql)]
        for (name, expected) in hints {
            XCTAssertEqual(LanguageDetector.language(forAlias: name), expected, name)
        }
        XCTAssertNil(LanguageDetector.language(forAlias: "unknown"))
        XCTAssertEqual(LanguageDetector.detect(content: "#!/usr/bin/env lua5.4\r\n").source, .shebang)
        XCTAssertEqual(LanguageDetector.detect(content: "#!/usr/bin/env tsx\n").language, .typescript)
    }
}
