import Foundation
import LiteEditCore
@testable import LiteEditSyntax
import XCTest

final class N6DocumentSymbolTests: XCTestCase {
    func testTierOneSnapshotsReadNamesKindsAndUTF16NavigationRanges() throws {
        let fixtures: [(DocumentLanguage, String, [(String, SyntaxDocumentSymbol.Kind)])] = [
            (.go, "package demo\n// 中文🙂\ntype Widget struct { Field int }; func (w Widget) Work() {}; func help() {}",
             [("demo", .namespace), ("Widget", .type), ("Field", .property), ("Work", .method), ("help", .function)]),
            (.swift, "// 中文🙂\nstruct Widget { let size = 0; func work() {} }; func help() {}",
             [("Widget", .type), ("size", .property), ("work", .method), ("help", .function)]),
            (.rust, "// 中文🙂\nstruct Widget { size: usize }\nimpl Widget { fn work(&self) {} }\nfn help() {}",
             [("Widget", .type), ("size", .property), ("work", .method), ("help", .function)]),
            (.typescript, "// 中文🙂\nclass Widget { size = 0; work() {} }\nconst help = () => {};",
             [("Widget", .type), ("size", .property), ("work", .method), ("help", .function)]),
            (.python, "# 中文🙂\nclass Widget:\n size = 0\n def work(self):\n  pass\ndef help():\n pass\n",
             [("Widget", .type), ("size", .property), ("work", .method), ("help", .function)]),
        ]
        for (language, text, expected) in fixtures {
            let source = text.replacingOccurrences(of: "\n", with: "\r\n") as NSString
            let tree = try TreeSitterDocumentSession(language: language, content: source as String,
                                                     revision: 0, registry: .shared).snapshot()
            let symbols = tree.documentSymbols()
            XCTAssertEqual(symbols.map(\.name), expected.map(\.0), language.rawValue)
            XCTAssertEqual(symbols.map(\.kind), expected.map(\.1), language.rawValue)
            for symbol in symbols {
                XCTAssertEqual(source.substring(with: symbol.range), symbol.name)
                XCTAssertEqual(symbol.line, TextCoordinateMap(source as String).uiPosition(atUTF16Offset: symbol.range.location).line)
            }
            XCTAssertEqual(tree.documentSymbols(), symbols)
        }
    }

    @MainActor
    func testLocalSymbolsUseMatchingRevisionAndMarkdownHeadingsIgnoreFences() async {
        let service = SyntaxService()
        var document = Document(content: "package symbols\nfunc old() {}\n", language: .go)
        let initial = await service.documentSymbols(for: document)
        XCTAssertEqual(initial.map(\.name), ["symbols", "old"])
        document.updateContent("package symbols\nfunc new() {}\n")
        service.update(document) { _ in }
        let updated = await service.documentSymbols(for: document)
        XCTAssertEqual(updated.map(\.name), ["symbols", "new"])

        let markdown = Document(content: "# 中文🙂 ###\n\n~~~sh\n# fenced\n~~~\n\nSetext 🙂\n---------\n\n## Final",
                                language: .markdown)
        let headings = await service.documentSymbols(for: markdown)
        XCTAssertEqual(headings.map(\.name), ["中文🙂", "Setext 🙂", "Final"])
        XCTAssertEqual(headings.map(\.line), [1, 7, 10])
        XCTAssertEqual(headings.map(\.kind), [.heading, .heading, .heading])
    }
}
