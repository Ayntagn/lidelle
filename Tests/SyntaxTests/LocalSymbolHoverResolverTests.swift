import Foundation
import LiteEditCore
import LiteEditSyntax
import XCTest

final class LocalSymbolHoverResolverTests: XCTestCase {
    @MainActor
    func testGoMethodKeepsItsReceiverAndMultilineSignature() async throws {
        let content = """
        package memberlist

        // Probe checks the peer.
        // It returns an error if unreachable.
        func (m *Memberlist) Probe(
            peer string,
            attempts int,
        ) error { return nil }

        func use(m *Memberlist) { m.Probe("peer", 3) }
        """
        let declaration = try await resolve("memberlist.go", source: content, symbol: "Probe")
        XCTAssertEqual(declaration.kind, .method)
        XCTAssertEqual(declaration.signature, "func (m *Memberlist) Probe(\n    peer string,\n    attempts int,\n) error")
        XCTAssertEqual(declaration.documentation, "Probe checks the peer.\nIt returns an error if unreachable.")
        XCTAssertEqual(declaration.line, 5)
    }

    @MainActor
    func testSwiftRustTypeScriptAndPythonDocumentation() async throws {
        for (file, source, signature, doc) in [
            ("source.swift", "/// Fetches a value.\npublic func fetch(value: Int) -> Int { value }\nfetch(value: 1)",
             "public func fetch(value: Int) -> Int", "Fetches a value."),
            ("source.rs", "/// Fetches a value.\npub fn fetch(value: i32) -> i32 { value }\nfn main() { fetch(1); }",
             "pub fn fetch(value: i32) -> i32", "Fetches a value."),
            ("source.ts", "/**\n * Fetches a value.\n */\nexport function fetch(value: number): number { return value; }\nfetch(1)",
             "export function fetch(value: number): number", "Fetches a value."),
            ("source.py", "def fetch(value: int) -> int:\n    \"\"\"Fetches a value.\"\"\"\n    return value\nfetch(1)",
             "def fetch(value: int) -> int:", "Fetches a value."),
        ] {
            let declaration = try await resolve(file, source: source, symbol: "fetch")
            XCTAssertEqual(declaration.signature, signature, file)
            XCTAssertEqual(declaration.documentation, doc, file)
        }
    }

    @MainActor
    func testCrossFileSamePackagePrefersUnsavedOpenDocument() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let use = Document(fileURL: directory.appendingPathComponent("main.go"),
                           content: "package memberlist\nfunc f() { NewMemberlist() }")
        let definition = directory.appendingPathComponent("memberlist.go")
        let onDisk = "package memberlist\n// On disk.\nfunc NewMemberlist() {}"
        try onDisk.write(to: definition, atomically: true, encoding: .utf8)
        try "package memberlist_test\nfunc NewMemberlist() {}".write(
            to: directory.appendingPathComponent("a_test.go"), atomically: true, encoding: .utf8)
        let resolver = LocalSymbolHoverResolver()
        let match = try XCTUnwrap(reference(in: use, at: "NewMemberlist"))
        let diskResult = await resolver.otherDeclarations(for: match, in: use, openDocuments: [], workspace: directory)
        XCTAssertEqual(diskResult.compactMap { $0.url?.lastPathComponent }, [definition.lastPathComponent])
        XCTAssertEqual(diskResult.first?.documentation, "On disk.")
        let open = Document(fileURL: definition, content: onDisk.replacingOccurrences(of: "On disk.", with: "Unsaved."))
        let openResult = await resolver.otherDeclarations(for: match, in: use, openDocuments: [open], workspace: directory)
        XCTAssertEqual(openResult.first?.documentation, "Unsaved.")
        let openWithoutDefinition = Document(fileURL: definition, content: "package memberlist")
        let missing = await resolver.otherDeclarations(for: match, in: use, openDocuments: [openWithoutDefinition], workspace: directory)
        XCTAssertTrue(missing.isEmpty)
    }

    func testPassiveReferenceRejectsWhitespaceAndPunctuation() throws {
        let source = "  Ａβ.method(), other" as NSString
        let method = source.range(of: "method")
        XCTAssertNil(LocalSymbolHoverResolver.reference(in: source, at: 0))
        XCTAssertNil(LocalSymbolHoverResolver.reference(in: source, at: NSMaxRange(method)))
        let reference = try XCTUnwrap(LocalSymbolHoverResolver.reference(in: source, at: method.location + 1))
        XCTAssertEqual(reference.name, "method")
        XCTAssertEqual(reference.qualifier, "Ａβ")
        XCTAssertEqual(reference.range, method)
    }

    @MainActor
    private func resolve(_ file: String, source: String, symbol: String) async throws -> LocalSymbolHoverResolver.Declaration {
        let document = Document(fileURL: URL(fileURLWithPath: "/fixture/\(file)"), content: source)
        let match = try XCTUnwrap(reference(in: document, at: symbol))
        let declarations = await SyntaxService().hoverDeclarations(for: document, reference: match)
        return try XCTUnwrap(declarations.first)
    }

    private func reference(in document: Document, at name: String) -> LocalSymbolHoverResolver.Reference? {
        let source = document.content as NSString
        return LocalSymbolHoverResolver.reference(in: source, at: source.range(of: name, options: .backwards).location)
    }
}
