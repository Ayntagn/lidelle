import CTreeSitter
import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class ExternalGrammarTests: XCTestCase {
    func testSwiftPMBuildProvidesGrammarImages() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        for grammar in ExternalGrammar.allCases {
            let name = grammar.imageName
            XCTAssertTrue(FileManager.default.fileExists(atPath: products.appendingPathComponent(name).path), name)
        }
    }

    func testCompressedTablesRejectCorruptionAndWrongGrammar() throws {
        let resources = try LanguageRegistry.resources()
        let products = resources.bundleURL.deletingLastPathComponent()
        for grammar in ExternalGrammar.allCases {
            let original = try grammar.blob(in: resources)
            let wrongGrammar: ExternalGrammar = grammar == .swift ? .typescript : .swift
            let invalid: [Data] = try [Data(), original.dropLast(), wrongGrammar.blob(in: resources)] +
                [0, 8, 24, 36, 40, original.count / 2].map { offset in
                    var corrupt = original
                    corrupt[offset] ^= 0xff
                    return corrupt
                }
            for blob in invalid {
                XCTAssertThrowsError(try grammar.open(blob: blob, directory: products)) { error in
                    XCTAssertEqual(error as? ExternalGrammar.LoadError, .invalidTables(grammar.rawValue))
                }
            }
            let first = try grammar.load()
            XCTAssertEqual(ts_language_version(first.language), 14)
            XCTAssertEqual(try grammar.load().language, first.language)
        }
    }

    func testTSXUsesTheVendoredJSXDialect() async throws {
        let source = """
        export function Card<T>(props: { label: T }) {
            return <section data-kind="card">{String(props.label)}</section>;
        }
        """
        let document = Document(fileURL: URL(fileURLWithPath: "/Card.tsx"), content: source)
        let worker = SyntaxWorker(registry: .shared)
        let parsed = await worker.treeSnapshot(for: document)
        let tree = try XCTUnwrap(parsed)
        XCTAssertFalse(ts_node_has_error(ts_tree_root_node(tree.tree)))
        XCTAssertTrue(sExpression(tree).contains("jsx_element"))
        XCTAssertEqual(tree.documentSymbols().first?.name, "Card")
    }

    func testSwiftAndTypeScriptSyntaxAcrossIncrementalEdits() throws {
        let swift = #"""
        // 👩‍💻
        struct Box<T> {
            func render(_ value: T) async -> String {
                let format = { "value: \($0)" }
                return format(await fetch(value))
            }
        }
        """#
        let typescript = """
        // 👩‍💻
        @sealed
        class Box<T> {
            async render(value: T): Promise<string> {
                const format = (x: T) => `value: ${x}`;
                return format(await fetch(value));
            }
        }
        """
        for (language, source) in [(DocumentLanguage.swift, swift), (.typescript, typescript)] {
            let registry = LanguageRegistry()
            let grammar = try XCTUnwrap(registry.grammar(for: language))
            XCTAssertEqual(ts_language_version(grammar.language), 14)
            let session = try TreeSitterDocumentSession(language: language, content: source, revision: 0, registry: registry)
            let original = session.snapshot()
            XCTAssertFalse(ts_node_has_error(ts_tree_root_node(original.tree)), "\(language)")
            let fetch = (source as NSString).range(of: "fetch")
            XCTAssertEqual(original.stickyHeaders(at: fetch.location).map(\.line),
                           language == .swift ? [2, 3] : [2, 4])
            XCTAssertEqual(original.documentSymbols().first?.name, "Box")
            XCTAssertEqual(original.documentSymbols().dropFirst().map(\.name), ["render"])
            XCTAssertGreaterThanOrEqual(original.foldRegions().count, 2)
            XCTAssertEqual(original.bracketTokens(in: fetch).count, 0)
            XCTAssertNotNil(original.bracketPair(at: NSMaxRange(fetch)))
            XCTAssertTrue(original.tokens(in: NSRange(location: 0, length: original.length)).contains { $0.role == .comment })

            let invoked = (source as NSString).range(of: "fetch(value)")
            XCTAssertEqual(original.bracketTokens(in: invoked).map(\.depth), [3, 3])
            let edited = (source as NSString).replacingCharacters(in: invoked, with: "fetch(")
            let edit = SyntaxEdit(oldRange: invoked, newRange: NSRange(location: invoked.location, length: 6))
            _ = try session.applyEdit(edit, content: edited, revision: 1)
            let incremental = session.snapshot()
            let full = try TreeSitterDocumentSession(language: language, content: edited, revision: 1, registry: registry).snapshot()
            XCTAssertTrue(ts_node_has_error(ts_tree_root_node(incremental.tree)))
            XCTAssertEqual(sExpression(incremental), sExpression(full))
            let range = NSRange(location: 0, length: full.length)
            XCTAssertEqual(incremental.tokens(in: range), full.tokens(in: range))
        }
    }

    private func sExpression(_ snapshot: TreeSitterHighlightSnapshot) -> String {
        let string = ts_node_string(ts_tree_root_node(snapshot.tree))!
        defer { free(string) }
        return String(cString: string)
    }
}
