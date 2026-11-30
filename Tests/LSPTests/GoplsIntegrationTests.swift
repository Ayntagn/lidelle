import Foundation
import LiteEditCore
import LiteEditLSP
import LiteEditSyntax
import XCTest

final class GoplsIntegrationTests: XCTestCase {
    func testGoCodeIntelligenceOverRealStdio() async throws {
        guard let gopls = await LanguageServerManager.discover() else {
            throw XCTSkip("gopls is unavailable")
        }
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteEdit Go 世界 \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let mainURL = workspace.appendingPathComponent("main.go")
        let helperURL = workspace.appendingPathComponent("helper.go")
        let mainSource = """
            package phase4

            func answer() string {
            \tprefix:=\"世界🙂\"; value:=helper(prefix)
            \treturn value
            }

            """
        let helperSource = """
            package phase4

            // helper returns a localized value 世界🙂.
            func helper(value string) string { return value }

            """
        try "module example.com/liteedit/phase4\n\ngo 1.22\n".write(
            to: workspace.appendingPathComponent("go.mod"), atomically: true, encoding: .utf8
        )
        try mainSource.write(to: mainURL, atomically: true, encoding: .utf8)
        try helperSource.write(to: helperURL, atomically: true, encoding: .utf8)

        let notifications = AsyncStream<LSPServerEvent>.makeStream()
        defer { notifications.continuation.finish() }
        let manager = LanguageServerManager(environment: try goEnvironment(in: workspace), onEvent: {
            notifications.continuation.yield($0)
        })
        do {
            try await manager.start(root: workspace, executable: gopls)
            var main = try Document.open(url: mainURL)
            var helper = try Document.open(url: helperURL)
            XCTAssertTrue(helper.updateContent(helperSource + "// Editor overlay.\n"))
            try await manager.open(main)
            try await manager.open(helper)
            try await assertNavigation(manager, main: main, helper: helper)
            try await assertFormattingAndEdits(manager, main: main, helper: helper)
            try await assertClosedFileUpdates(manager, main: main, helper: helper)

            let diagnosticsURI = LSPFileURI.encode(mainURL)
            XCTAssertTrue(main.updateContent(mainSource + "\nfunc broken() string { return missingPhaseFour }\n"))
            await manager.change(main)
            let report = try await diagnostics(in: notifications.stream, uri: diagnosticsURI) {
                $0.diagnostics.contains { $0.message.contains("missingPhaseFour") }
            }
            let error = try XCTUnwrap(report.diagnostics.first { $0.message.contains("missingPhaseFour") })
            XCTAssertEqual(error.severity?.rawValue, 1)
            let errorRange = try XCTUnwrap(error.range.utf16Range(in: main.content))
            XCTAssertEqual((main.content as NSString).substring(with: errorRange), "missingPhaseFour")
            if let version = report.version { XCTAssertEqual(version, main.revision) }
            let actions = try await manager.codeActions(document: main, range: error.range, diagnostics: [error])
            XCTAssertTrue(actions.contains { $0.title.contains("missingPhaseFour") })

            XCTAssertTrue(main.updateContent(mainSource))
            await manager.change(main)
            let restoredRevision = main.revision
            let cleared = try await diagnostics(in: notifications.stream, uri: diagnosticsURI) {
                $0.diagnostics.isEmpty && ($0.version == nil || $0.version == restoredRevision)
            }
            XCTAssertTrue(cleared.diagnostics.isEmpty)
            try await manager.save(main)
            try await manager.close(main.id)
        } catch {
            await manager.shutdown()
            throw error
        }
        await manager.shutdown()
    }

    private func assertNavigation(_ manager: LanguageServerManager, main: Document, helper: Document) async throws {
        let caller = (main.content as NSString).range(of: "helper")
        let helperURL = try XCTUnwrap(helper.fileURL).resolvingSymlinksInPath().standardizedFileURL
        let definitions = try await manager.definition(document: main, offset: caller.location)
        XCTAssertEqual(definitions.count, 1)
        let definition = try XCTUnwrap(definitions.first)
        XCTAssertEqual(LSPFileURI.decode(definition.uri), helperURL)
        XCTAssertEqual(definition.range.start, LSPPosition(line: 3, character: 5))
        XCTAssertEqual(definition.range.end, LSPPosition(line: 3, character: 11))

        let references = try await manager.references(document: main, offset: caller.location, includeDeclaration: true)
        let mainURI = LSPFileURI.encode(try XCTUnwrap(main.fileURL))
        XCTAssertEqual(Set(references.map(\.uri)), [mainURI, definition.uri])
        XCTAssertTrue(references.contains {
            $0.uri == mainURI && $0.range.start == LSPPosition(line: 3, character: 24)
        })

        let hover = try await manager.hover(document: main, offset: caller.location)
        let documentation = try XCTUnwrap(hover?.text)
        XCTAssertTrue(documentation.contains("helper"))
        XCTAssertTrue(documentation.contains("localized value 世界🙂"))

        let symbols = try await manager.documentSymbols(document: main)
        let answer = try XCTUnwrap(symbols.first { $0.name == "answer" })
        XCTAssertEqual(answer.selectionRange.start, LSPPosition(line: 2, character: 5))
        let workspaceSymbols = try await manager.workspaceSymbols(query: "helper")
        XCTAssertTrue(workspaceSymbols.contains { $0.name == "helper" && $0.location.uri == definition.uri })
    }

    private func assertFormattingAndEdits(_ manager: LanguageServerManager, main: Document, helper: Document) async throws {
        let caller = (main.content as NSString).range(of: "helper")
        let workspaceEdit = try await manager.rename(document: main, offset: caller.location, newName: "renamedHelper")
        let edits = try XCTUnwrap(workspaceEdit).textDocumentEdits()
        XCTAssertEqual(edits.count, 2)
        for (document, old, new) in [(main, "helper(prefix)", "renamedHelper(prefix)"),
                                      (helper, "func helper(", "func renamedHelper(")] {
            let uri = LSPFileURI.encode(try XCTUnwrap(document.fileURL))
            let edit = try XCTUnwrap(edits.first { $0.textDocument.uri == uri })
            if let version = edit.textDocument.version { XCTAssertEqual(version, document.revision) }
            let renamed = try LSPTextEditApplier.apply(textEdits: edit.edits, to: document.content)
            XCTAssertTrue(renamed.contains(new))
            XCTAssertFalse(renamed.contains(old))
            XCTAssertTrue(renamed.contains("世界🙂"))
        }

        let formatEdits = try await manager.format(document: main)
        XCTAssertFalse(formatEdits.isEmpty)
        let formatted = try LSPTextEditApplier.apply(textEdits: formatEdits, to: main.content)
        XCTAssertTrue(formatted.contains("prefix := \"世界🙂\""))
        XCTAssertTrue(formatted.contains("value := helper(prefix)"))

        let documentRange = try XCTUnwrap(LSPRange(
            utf16Range: NSRange(location: 0, length: main.content.utf16.count), in: main.content
        ))
        let inlays = try await manager.inlayHints(document: main, range: documentRange)
        XCTAssertTrue(inlays.contains { $0.label == "string" })
        let semantic = try await manager.semanticTokens(document: main)
        XCTAssertTrue(semantic.contains(SemanticTokenSpan(range: caller, role: .function)))
    }

    private func assertClosedFileUpdates(_ manager: LanguageServerManager, main: Document, helper: Document) async throws {
        try await manager.close(helper.id)
        let url = try XCTUnwrap(helper.fileURL)
        let uri = LSPFileURI.encode(url)
        let call = (main.content as NSString).range(of: "helper").location
        let rename = try await manager.rename(document: main, offset: call, newName: "renamedWhileClosed")
        let edits = try XCTUnwrap(rename).textDocumentEdits()
        let closed = try XCTUnwrap(edits.first { $0.textDocument.uri == uri })
        XCTAssertTrue(closed.textDocument.version == nil || closed.textDocument.version == 0)
        let renamed = try LSPTextEditApplier.apply(textEdits: closed.edits, to: helper.savedContent)
        XCTAssertTrue(renamed.contains("func renamedWhileClosed("))

        let updated = "\n" + helper.savedContent.replacingOccurrences(of: "returns a localized", with: "returns an updated")
        try updated.write(to: url, atomically: true, encoding: .utf8)
        try await manager.didChangeFiles([url])
        let definitions = try await manager.definition(document: main, offset: call)
        let definition = try XCTUnwrap(definitions.first)
        XCTAssertEqual(definition.uri, uri)
        XCTAssertEqual(definition.range.start, LSPPosition(line: 4, character: 5))
        let hover = try await manager.hover(document: main, offset: call)
        XCTAssertTrue(try XCTUnwrap(hover?.text).contains("returns an updated value 世界🙂"))
    }

    private func goEnvironment(in workspace: URL) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in ["GOCACHE", "GOPATH", "GOMODCACHE", "GOPLSCACHE"] {
            let directory = workspace.appendingPathComponent(key.lowercased(), isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            environment[key] = directory.path
        }
        environment["GOENV"] = "off"
        environment["GOFLAGS"] = ""
        environment["GOTOOLCHAIN"] = "local"
        environment["GOPROXY"] = "off"
        environment["GOSUMDB"] = "off"
        environment["GOWORK"] = "off"
        return environment
    }

    private func diagnostics(
        in notifications: AsyncStream<LSPServerEvent>, uri: String,
        matching: @escaping @Sendable (LSPPublishDiagnosticsParams) -> Bool
    ) async throws -> LSPPublishDiagnosticsParams {
        try await withThrowingTaskGroup(of: LSPPublishDiagnosticsParams.self) { group in
            group.addTask {
                for await event in notifications {
                    switch event {
                    case .diagnostics(let report) where report.uri == uri && matching(report): return report
                    case .disconnected: throw DiagnosticFailure.disconnected
                    default: continue
                    }
                }
                throw DiagnosticFailure.disconnected
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw DiagnosticFailure.timedOut
            }
            defer { group.cancelAll() }
            guard let report = try await group.next() else { throw DiagnosticFailure.disconnected }
            return report
        }
    }

    private enum DiagnosticFailure: Error { case timedOut, disconnected }
}
