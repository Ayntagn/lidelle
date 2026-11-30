import Foundation
import LiteEditCore
@testable import LiteEditLSP
import XCTest

final class N6LanguageServerTests: XCTestCase {
    func testActiveParameterUsesUTF16LabelOffsetsAndSelectedSignature() throws {
        let data = Data(#"""
        {"activeSignature":1,"activeParameter":0,"signatures":[{"label":"other()"},
         {"label":"call(🙂: Int, value: String)","activeParameter":1,
          "parameters":[{"label":[5,12]},{"label":[14,27]}]}]}
        """#.utf8)
        let help = try JSONDecoder().decode(LSPSignatureHelp.self, from: data)
        let signature = try XCTUnwrap(help.selectedSignature)
        let range = try XCTUnwrap(help.activeParameterRange)
        XCTAssertEqual((signature.label as NSString).substring(with: range), "value: String")
    }

    func testNegotiatesCapabilitiesAndSyncWithoutAssumingProviderSupport() throws {
        let capabilities = try LSPServerCapabilities(.object([
            "positionEncoding": .string("utf-8"),
            "textDocumentSync": .object([
                "change": .integer(2), "openClose": .bool(false),
                "save": .object(["includeText": .bool(true)]),
            ]),
            "hoverProvider": .bool(false),
            "definitionProvider": .bool(true),
            "signatureHelpProvider": .object([
                "triggerCharacters": .array([.string("("), .string(",")]),
                "retriggerCharacters": .array([.string(",")]),
            ]),
        ]))
        XCTAssertEqual(capabilities.positionEncoding, .utf8)
        XCTAssertFalse(capabilities.supports(.hover))
        XCTAssertTrue(capabilities.supports(.definition))
        XCTAssertTrue(capabilities.supports(.signatureHelp))
        XCTAssertEqual(capabilities.signatureTriggerCharacters, ["(", ","])
        XCTAssertEqual(capabilities.signatureRetriggerCharacters, [","])
    }

    func testUTF8PositionsRejectOffsetsInsideScalarsAndCRLFPairs() throws {
        let codec = LSPUTF8Coordinates("🙂界\r\ne\u{301}x")
        let emojiEnd = try codec.convert(LSPPosition(line: 0, character: 4), direction: .fromWire)
        XCTAssertEqual(emojiEnd, LSPPosition(line: 0, character: 2))
        XCTAssertThrowsError(try codec.convert(LSPPosition(line: 0, character: 5), direction: .fromWire))
        XCTAssertThrowsError(try codec.convert(LSPPosition(line: 0, character: 4), direction: .toWire))
        let combiningEnd = try codec.convert(LSPPosition(line: 1, character: 2), direction: .toWire)
        XCTAssertEqual(combiningEnd, LSPPosition(line: 1, character: 3))
    }

    func testSeparateRootsAndSharedTypeScriptJavaScriptPreset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nested = root.appendingPathComponent("subdirectory", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["go.mod", "Package.swift", "Cargo.toml", "tsconfig.json", "pyproject.toml"] {
            try Data().write(to: root.appendingPathComponent(file))
        }
        let extensions: [(String, LanguageServerPreset)] = [
            ("go", .gopls), ("swift", .sourcekitLSP), ("rs", .rustAnalyzer),
            ("ts", .typescriptLanguageServer), ("jsx", .typescriptLanguageServer), ("py", .pyright),
        ]
        for (ext, preset) in extensions {
            let document = Document(fileURL: nested.appendingPathComponent("source.\(ext)"))
            let key = try XCTUnwrap(LanguageServerManager.sessionKey(for: document))
            XCTAssertEqual(LSPFileURI.encode(key.root), LSPFileURI.encode(root))
            XCTAssertEqual(key.serverID, preset.rawValue)
        }
        let python = Document(fileURL: nested.appendingPathComponent("source.py"))
        XCTAssertEqual(LanguageServerManager.sessionKey(for: python, configuration: .init(presetID: "ruff"))?.serverID, "ruff")
        XCTAssertNil(LanguageServerManager.sessionKey(for: python, configuration: .init(enabled: false)))
        let text = Document(fileURL: nested.appendingPathComponent("source.txt"))
        XCTAssertNil(LanguageServerManager.sessionKey(for: text))
        XCTAssertNotNil(LanguageServerManager.sessionKey(for: text, configuration: .init(executablePath: "/usr/bin/true")))
        let ts = Document(fileURL: nested.appendingPathComponent("one.ts"))
        let js = Document(fileURL: nested.appendingPathComponent("two.js"))
        let custom = LanguageServerConfiguration(arguments: ["--stdio"])
        XCTAssertEqual(LanguageServerManager.sessionKey(for: ts), LanguageServerManager.sessionKey(for: js))
        XCTAssertNotEqual(LanguageServerManager.sessionKey(for: ts, configuration: custom),
                          LanguageServerManager.sessionKey(for: js, configuration: custom))
    }
}

extension N6LanguageServerTests {
    func testMultiplePresetsShareOnlyTheirOwnRootAndServer() async throws {
        let projects = try ServerFixture()
        defer { projects.remove() }
        let root = try projects.project("main")
        let anotherRoot = try projects.project("another")
        let docs = [
            Document(fileURL: root.appendingPathComponent("main.go"), content: "🙂界 x"),
            Document(fileURL: root.appendingPathComponent("main.swift"), content: "🙂界 x"),
            Document(fileURL: root.appendingPathComponent("main.rs"), content: "🙂界 x"),
            Document(fileURL: root.appendingPathComponent("main.ts"), content: "🙂界 x"),
            Document(fileURL: root.appendingPathComponent("main.jsx"), content: "🙂界 x"),
            Document(fileURL: root.appendingPathComponent("main.py"), content: "🙂界 x"),
            Document(fileURL: anotherRoot.appendingPathComponent("main.go"), content: "🙂界 x"),
        ]
        let manager = LanguageServerManager(environment: projects.environment)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for document in docs {
                    group.addTask { try await manager.open(document, workspace: document.fileURL?.deletingLastPathComponent()) }
                }
                try await group.waitForAll()
            }
            let sessionKeys = await manager.sessionKeys
            XCTAssertEqual(sessionKeys.count, 6)
            let expected = ["gopls", "sourcekit-lsp", "rust-analyzer", "typescript-language-server",
                            "typescript-language-server", "pyright-langserver", "gopls"]
            for (document, name) in zip(docs, expected) {
                let hover = try await manager.hover(document: document, offset: 4)
                XCTAssertEqual(hover?.text, name)
                XCTAssertEqual(hover?.range?.start.character, 4)
                XCTAssertEqual(hover?.range?.end.character, 5)
                let symbols = try await manager.workspaceSymbols(query: "x", document: document)
                XCTAssertEqual(symbols.first?.name, name)
                XCTAssertEqual(symbols.first?.location.range.start.character, 4)
            }

            let source = docs[1]
            let help = try await manager.signatureHelp(document: source, offset: 4, triggerCharacter: "(")
            XCTAssertEqual(help?.selectedSignature?.label, "print(value: Int)")
            XCTAssertEqual(help?.activeParameterRange, NSRange(location: 6, length: 10))
            _ = try await manager.signatureHelp(document: source, offset: 4, retrigger: true, activeSignatureHelp: help)
            let swiftTrace = try projects.trace(.sourcekitLSP, in: root)
            let signatures = swiftTrace.filter { $0["method"] == .string("textDocument/signatureHelp") }
            XCTAssertEqual(signatures.first?["params"]?["position"]?["character"], .integer(8))
            XCTAssertEqual(signatures.first?["params"]?["context"]?["triggerCharacter"], .string("("))
            XCTAssertEqual(signatures.last?["params"]?["context"]?["triggerKind"], .integer(3))
            XCTAssertEqual(signatures.last?["params"]?["context"]?["isRetrigger"], .bool(true))
            XCTAssertNotNil(signatures.last?["params"]?["context"]?["activeSignatureHelp"])

            let tsTrace = try projects.trace(.typescriptLanguageServer, in: root)
            XCTAssertEqual(tsTrace.filter { $0["method"] == .string("initialize") }.count, 1)
            XCTAssertEqual(tsTrace.first?["argv"], .array([.string("--stdio")]))
            let opened = tsTrace.filter { $0["method"] == .string("textDocument/didOpen") }.compactMap {
                $0["params"]?["textDocument"]?["languageId"]?.string
            }
            XCTAssertEqual(Set(opened), ["typescript", "javascriptreact"])

            let edits = try await manager.format(document: source)
            XCTAssertEqual(try LSPTextEditApplier.apply(textEdits: edits, to: source.content), "🙂界 y")
            let completions = try await manager.completion(document: source, offset: 4)
            XCTAssertEqual(completions.first?.label, "completion")
            XCTAssertEqual(completions.first?.textEdit?.replacementRange?.start.character, 4)
            XCTAssertEqual(completions.first?.textEdit?.newText, "completion")
            let rename = try await manager.rename(document: source, offset: 4, newName: "newName")
            let renameEdits = try XCTUnwrap(rename).textDocumentEdits()
            XCTAssertEqual(try LSPTextEditApplier.apply(textEdits: renameEdits[0].edits, to: source.content), "🙂界 newName")

            var changed = source
            XCTAssertTrue(changed.updateContent("🙂界 w"))
            await manager.change(changed)
            do {
                _ = try await manager.hover(document: source, offset: 4)
                XCTFail("The edited document must reject an older revision.")
            } catch LSPConnectionError.staleDocument {}
            _ = try await manager.hover(document: changed, offset: 4)
            try await manager.save(changed)
            try await manager.close(changed.id)
            do {
                _ = try await manager.hover(document: changed, offset: 4)
                XCTFail("A closed document must not send a request or reopen its route.")
            } catch LSPConnectionError.disconnected {}

            let stopKey = try XCTUnwrap(LanguageServerManager.sessionKey(for: changed))
            await manager.stop(stopKey)
            let remaining = await manager.sessionKeys
            XCTAssertEqual(remaining.count, 5)
            let traceAfter = try projects.trace(.sourcekitLSP, in: root)
            let didChange = traceAfter.first { $0["method"] == .string("textDocument/didChange") }
            XCTAssertEqual(didChange?["params"]?["contentChanges"]?.array?.first?["range"]?["end"]?["character"], .integer(9))
            XCTAssertTrue(traceAfter.contains { $0["method"] == .string("textDocument/didSave") })
            XCTAssertTrue(traceAfter.contains { $0["method"] == .string("textDocument/didClose") })
            XCTAssertEqual(traceAfter.suffix(2).compactMap { $0["method"]?.string }, ["shutdown", "exit"])
        } catch {
            await manager.shutdown()
            throw error
        }
        await manager.shutdown()
        let remaining = await manager.sessionKeys
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCustomArgumentsDisabledLanguageAndWorkspacePATHSuppression() async throws {
        let projects = try ServerFixture()
        defer { projects.remove() }
        let root = try projects.project("main")
        let weak = Document(fileURL: root.appendingPathComponent("source"), content: "package main\nfunc run() {}")
        let custom = Document(fileURL: root.appendingPathComponent("main.txt"), content: "🙂界 x")
        let python = Document(fileURL: root.appendingPathComponent("main.py"), content: "🙂界 x")
        let manager = LanguageServerManager(environment: projects.environment)
        do {
            try await manager.open(weak, workspace: root, configuration: .init(executablePath: projects.command(.gopls).path))
            XCTFail("Weak content guesses must not launch a server.")
        } catch LSPConnectionError.unsupportedDocument {}
        do {
            try await manager.open(python, workspace: root, configuration: .init(enabled: false))
            XCTFail("Disabled preset must not launch a server.")
        } catch LSPConnectionError.unsupportedDocument {}
        let initial = await manager.sessionKeys
        XCTAssertTrue(initial.isEmpty)

        do {
            let key = try await manager.open(custom, workspace: root, configuration: .init(
                executablePath: projects.command(.ruff).path, arguments: ["server", "literal ; argument", ""]
            ))
            XCTAssertEqual(key.serverID, "custom.plainText")
            let hover = try await manager.hover(document: custom, offset: 4)
            XCTAssertEqual(hover?.text, "ruff")
            let trace = try projects.trace(.ruff, in: root)
            XCTAssertEqual(trace.first?["argv"], .array([.string("server"), .string("literal ; argument"), .string("")]))

            let configuration = LanguageServerConfiguration(presetID: "ruff")
            let pythonKey = try await manager.open(python, workspace: root, configuration: configuration)
            XCTAssertEqual(pythonKey.serverID, "ruff")
            do {
                _ = try await manager.documentSymbols(document: python)
                XCTFail("Unadvertised methods must not be requested.")
            } catch LSPConnectionError.unsupportedCapability {}
        } catch {
            await manager.shutdown()
            throw error
        }
        await manager.shutdown()

        let workspaceCommand = root.appendingPathComponent("ruff")
        try FileManager.default.copyItem(at: projects.command(.ruff), to: workspaceCommand)
        let discovered = await LanguageServerDiscovery.executable(
            preset: .ruff, configuredPath: nil, environment: ["PATH": root.path + ":" + projects.bin.path],
            excludedRoots: [LSPFileURI.canonicalURL(root)]
        )
        XCTAssertEqual(discovered, projects.command(.ruff).standardizedFileURL)
    }
}

private struct ServerFixture {
    let directory: URL
    let bin: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        bin = directory.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for preset in LanguageServerPreset.allCases {
            let command = command(preset)
            try Self.script.write(to: command, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        }
    }

    var environment: [String: String] { ["PATH": bin.path + ":/usr/bin:/bin"] }

    func command(_ preset: LanguageServerPreset) -> URL { bin.appendingPathComponent(preset.rawValue) }

    func project(_ name: String) throws -> URL {
        let root = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for marker in ["go.mod", "Package.swift", "Cargo.toml", "tsconfig.json", "pyproject.toml"] {
            try Data().write(to: root.appendingPathComponent(marker))
        }
        return root
    }

    func trace(_ server: LanguageServerPreset, in root: URL) throws -> [JSONValue] {
        let text = try String(contentsOf: root.appendingPathComponent(server.rawValue + ".trace"), encoding: .utf8)
        return try text.split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    static let script = #"""
    #!/usr/bin/python3
    import json, os, sys
    name = os.path.basename(sys.argv[0])
    log = open(name + ".trace", "a")
    pipe = sys.stdin.buffer
    out = sys.stdout.buffer
    start = {"line":0,"character":8}
    end = {"line":0,"character":9}
    selection = {"start":start,"end":end}
    opened = []
    while True:
        header = pipe.readline()
        if not header:
            break
        length = int(header.decode().split(":")[1])
        while pipe.readline().strip():
            pass
        request = json.loads(pipe.read(length))
        method = request["method"]
        params = request.get("params") or {}
        request["argv"] = sys.argv[1:]
        print(json.dumps(request), file=log, flush=True)
        if method == "exit":
            break
        if method == "textDocument/didOpen":
            opened.append(params["textDocument"]["uri"])
        if "id" not in request:
            continue
        result = None
        if method == "initialize":
            result = {"capabilities":{
                "positionEncoding":"utf-8",
                "textDocumentSync":{"openClose":True,"change":2,"save":{"includeText":True}},
                "hoverProvider":True,"workspaceSymbolProvider":True,"documentSymbolProvider":name != "ruff",
                "renameProvider":True,"documentFormattingProvider":True,"completionProvider":{"triggerCharacters":["."]},
                "signatureHelpProvider":{"triggerCharacters":["(",","]},
            }}
        elif method == "textDocument/hover":
            result = {"contents":name,"range":selection}
        elif method == "textDocument/signatureHelp":
            result = {"signatures":[{"label":"print(value: Int)","parameters":[{"label":[6,16]}]}]}
        elif method == "textDocument/formatting":
            result = [{"range":selection,"newText":"y"}]
        elif method == "textDocument/rename":
            result = {"changes":{params["textDocument"]["uri"]:[{"range":selection,"newText":params["newName"]}]}}
        elif method == "textDocument/completion":
            result = {"isIncomplete":False,"items":[{"label":"completion","textEdit":{"insert":selection,"replace":selection,"newText":"completion"}}]}
        elif method == "workspace/symbol":
            result = [{"name":name,"kind":12,"location":{"uri":opened[-1],"range":selection}}]
        payload = json.dumps({"jsonrpc":"2.0","id":request["id"],"result":result}).encode()
        out.write(f"Content-Length: {len(payload)}\r\n\r\n".encode() + payload)
        out.flush()
    """#
}
