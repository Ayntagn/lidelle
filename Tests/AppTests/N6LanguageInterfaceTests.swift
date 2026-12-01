@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginLanguageSupport
import LiteEditPluginReviewWindow
import LiteEditPluginSourceControl
import AppKit
import LiteEditCore
@testable import LiteEditEditor
@testable import LiteEditApp
import XCTest

final class N6LanguageInterfaceTests: XCTestCase {
    @MainActor
    func testOfflineDocumentPickerFiltersAndRevealsFoldedSymbol() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let source = "# Parent\n\nOverview\n\n## Child Heading\n\nDetails\n\n# End\n"
        try fixture.open("outline.md", source: source)
        let editor = coordinator.activeEditor
        editor.refreshFolds()
        editor.toggleFold(at: 1)
        let destination = (source as NSString).range(of: "Child Heading")
        XCTAssertTrue(editor.paneFolds.touchesHidden(destination))
        XCTAssertTrue(fixture.commands.execute(.documentSymbolPicker))
        try await waitUntil { fixture.picker?.resultTitles.contains("Child Heading") == true }
        let picker = try XCTUnwrap(fixture.picker)
        let field = try XCTUnwrap(picker.firstResponder as? NSTextView)
        let control = try XCTUnwrap(field.delegate as? NSTextField)
        control.stringValue = "chh"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: control))
        XCTAssertEqual(picker.resultTitles, ["Child Heading"])
        picker.confirmSelection(at: 0)
        XCTAssertEqual(editor.selectedUTF16Range, destination)
        XCTAssertFalse(editor.paneFolds.touchesHidden(destination))
        XCTAssertTrue(coordinator.navigationHistory.canGoBack)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testDocumentPickerUsesTreeSitterWhenExternalServerIsDisabled() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.coordinator.settings.languageServerConfigurations[.swift] = .init(enabled: false)
        try fixture.open("sample.swift", source: "struct Example {\n    func cachedSymbol() {}\n}\n")
        XCTAssertTrue(fixture.commands.execute(.documentSymbolPicker))
        try await waitUntil { fixture.picker?.resultTitles.contains("cachedSymbol") == true }
        XCTAssertEqual(fixture.picker?.resultTitles, ["Example", "cachedSymbol"])
        XCTAssertFalse(fixture.coordinator.drawerVC.activityMessages.contains { $0.contains("sourcekit-lsp") })
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testPeekDefinitionUsesLocalSymbolsBeforeStartingOnDemandServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer(definitionLines: [7, 8])
        coordinator.settings.lspStartupMode = .onDemand
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try "def remote():\n    pass\n".write(to: fixture.directory.appendingPathComponent("definitions.py"),
                                             atomically: true, encoding: .utf8)
        let source = "def local():\n    pass\n\ndef shadowed():\n    pass\n\nlocal()\nremote()\nshadowed()\n"
        try fixture.open("sample.py", source: source)

        func peek(_ call: String, expecting fileName: String) async throws {
            let offset = (source as NSString).range(of: call, options: .backwards).location
            XCTAssertTrue(coordinator.activeEditor.selectUTF16Range(NSRange(location: offset, length: 0)))
            XCTAssertTrue(fixture.commands.execute(.peekDefinition))
            try await waitUntil {
                (coordinator.reviewWindow as? ReviewWindowModule)?.panels.last?
                    .visibleEditor?.reviewDocument?.fileURL?.lastPathComponent == fileName
            }
            let review = try XCTUnwrap((coordinator.reviewWindow as? ReviewWindowModule)?.panels.last)
            review.dismiss(restoreFocus: true)
        }

        try await peek("local()", expecting: "sample.py")
        XCTAssertNil(fixture.serverPID, "A local peek must leave the server in standby.")
        XCTAssertTrue(fixture.serverMethods.isEmpty)

        try await peek("remote()", expecting: "definitions.py")
        XCTAssertNotNil(fixture.serverPID)
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)

        try await peek("shadowed()", expecting: "definitions.py")
        try await peek("local()", expecting: "sample.py")
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "textDocument/definition" }.count, 3)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testHoverStartsLanguageServerOnDemand() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let executable = try fixture.installServer()
        let coordinator = fixture.coordinator
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("sample.py", source: "def local_name():\n    return 42\n")

        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertFalse(fixture.serverMethods.contains("initialize"))
        XCTAssertTrue(fixture.commands.execute(.hoverDocumentation))
        try await waitUntil { fixture.serverMethods.contains("textDocument/hover") }
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)
        XCTAssertTrue(coordinator.languageSupport?.canStopLanguageServer == true)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testStopCommandClearsDecorationsAndTerminatesTheServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("sample.py", source: "def local_name():\n    return 42\n")
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        let editor = coordinator.activeEditor
        let presentation = try XCTUnwrap(editor.documentPresentation)
        let textView = try XCTUnwrap(editor.textView as? EditorTextView)
        let layout = try XCTUnwrap(textView.layoutManager)
        let firstLine = NSRange(location: 0, length: 14)
        let underline = { layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 4, effectiveRange: nil) }
        let semanticTokens = { presentation.syntax.highlights(for: document, in: firstLine).semantic }
        let hints = { textView.inlayHints.placements(in: textView.visibleRect, textView: textView).map(\.label) }

        XCTAssertTrue(fixture.commands.execute(.startLanguageServer))
        try await waitUntil(details: { fixture.serverMethods.joined(separator: ", ") }) {
            underline() != nil && !semanticTokens().isEmpty && hints() == ["mock hint"]
        }
        let pid = try XCTUnwrap(fixture.serverPID)
        XCTAssertTrue(fixture.commands.execute(.stopLanguageServer))
        XCTAssertNil(coordinator.languageSupport?.activeLanguageServerStatus)
        XCTAssertFalse(coordinator.languageSupport?.canStopLanguageServer == true)
        XCTAssertNil(underline())
        XCTAssertTrue(semanticTokens().isEmpty)
        XCTAssertTrue(hints().isEmpty)
        try await waitUntil { fixture.serverExited(pid) }
        XCTAssertTrue(fixture.serverMethods.contains("shutdown"))
        XCTAssertTrue(fixture.serverMethods.contains("exit"))

        coordinator.documents.updateContent(id: document.id, content: document.content + "\n")
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testExplicitStartRecoversFromServerDisconnectDuringStartup() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
        try Data().write(to: fixture.directory.appendingPathComponent("lsp-disconnect-once"))
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("sample.py", source: "def sample():\n    pass\n")

        XCTAssertTrue(fixture.commands.execute(.startLanguageServer))
        try await waitUntil(details: { fixture.serverMethods.joined(separator: ", ") }) {
            guard let pid = fixture.serverPID else { return false }
            return fixture.serverMethods.contains("initialized") && fixture.serverExited(pid)
                && coordinator.languageSupport?.canStopLanguageServer == false
        }
        let deadPID = try XCTUnwrap(fixture.serverPID)
        XCTAssertTrue(fixture.commands.execute(.startLanguageServer))
        try await waitUntil {
            fixture.serverMethods.contains("textDocument/didOpen")
                && coordinator.languageSupport?.activeLanguageServerStatus == "custom.python"
        }
        XCTAssertNotEqual(fixture.serverPID, deadPID)
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 2)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testStopCancelsPendingDemandFromAnotherTabOnTheSameServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("first.py", source: "def first():\n    pass\n", inNewTab: true)
        let first = try XCTUnwrap(coordinator.documents.activeDocumentID)
        let (module, _) = try await fixture.activateLanguageModule(idleTimeout: 300)
        defer { module.deactivate() }
        module.run(.startLanguageServer)
        try await waitUntil { fixture.serverMethods.contains("textDocument/didOpen") }
        let pid = try XCTUnwrap(fixture.serverPID)

        try fixture.open("second.py", source: "def second():\n    pass\n", inNewTab: true)
        module.run(.startLanguageServer)
        coordinator.documents.selectDocument(id: first)
        module.run(.stopLanguageServer)
        try await waitUntil { fixture.serverExited(pid) }
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertNil(module.activeLanguageServerStatus)
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)

        module.run(.startLanguageServer)
        try await waitUntil { fixture.serverMethods.filter { $0 == "initialize" }.count == 2 }
        module.deactivate()
        await module.waitForShutdown()
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testIdleTimerShutsDownTheLanguageServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let executable = try fixture.installServer()
        fixture.coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("sample.py", source: "def sample():\n    pass\n")
        let (module, _) = try await fixture.activateLanguageModule(idleTimeout: 0.75)
        defer { module.deactivate() }

        module.run(.startLanguageServer)
        try await waitUntil { module.activeLanguageServerStatus == "custom.python" && fixture.serverMethods.contains("textDocument/didOpen") }
        let pid = try XCTUnwrap(fixture.serverPID)
        try await waitUntil { module.activeLanguageServerStatus == nil && fixture.serverExited(pid) }
        XCTAssertTrue(fixture.serverMethods.contains("shutdown"))
        XCTAssertTrue(fixture.serverMethods.contains("exit"))
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)
        module.deactivate()
        await module.waitForShutdown()
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testClosingLastRoutedDocumentStopsServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        try fixture.open("first.py", source: "def first():\n    pass\n", inNewTab: true)
        XCTAssertTrue(fixture.commands.execute(.startLanguageServer))
        try await waitUntil { fixture.serverMethods.contains("textDocument/didOpen") }
        let pid = try XCTUnwrap(fixture.serverPID)
        try fixture.open("second.py", source: "def second():\n    pass\n", inNewTab: true)
        try await waitUntil { fixture.serverMethods.filter { $0 == "textDocument/didOpen" }.count == 2 }

        coordinator.closeCurrentTab()
        try await waitUntil { fixture.serverMethods.contains("textDocument/didClose") }
        XCTAssertEqual(kill(pid, 0), 0)
        XCTAssertFalse(fixture.serverMethods.contains("shutdown"))
        coordinator.closeCurrentTab()
        try await waitUntil { fixture.serverExited(pid) }
        XCTAssertTrue(fixture.serverMethods.contains("shutdown"))
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testSwitchingToOnDemandRetiresAnIdleAutomaticServer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let executable = try fixture.installServer()
        try fixture.open("sample.py", source: "def sample():\n    pass\n")
        let coordinator = fixture.coordinator
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        let (module, settings) = try await fixture.activateLanguageModule(idleTimeout: 0, mode: .automatic)
        defer { module.deactivate() }
        try await waitUntil { module.activeLanguageServerStatus == "custom.python" && fixture.serverMethods.contains("textDocument/didOpen") }
        let pid = try XCTUnwrap(fixture.serverPID)

        settings.lspStartupMode = .onDemand
        try await waitUntil { module.activeLanguageServerStatus == nil && fixture.serverExited(pid) }
        XCTAssertTrue(fixture.serverMethods.contains("shutdown"))
        module.deactivate()
        await module.waitForShutdown()
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testRoutedServerSymbolsAndNonStealingSignatureHelp() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
        coordinator.settings.lspStartupMode = .automatic
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        XCTAssertFalse(coordinator.drawerVC.activityMessages.contains { $0.contains("custom.python") })
        let source = "def local_name():\n    return 42\n\ncall"
        try fixture.open("sample.py", source: source)
        try await waitUntil(details: { coordinator.drawerVC.activityMessages.joined(separator: "\n") }) {
            coordinator.drawerVC.activityMessages.contains { $0.hasSuffix(L10n.text("Ready")) && $0.contains("custom.python") }
        }

        XCTAssertTrue(fixture.commands.execute(.documentSymbolPicker))
        try await waitUntil { fixture.picker?.resultTitles == ["Server symbol"] }
        let picker = try XCTUnwrap(fixture.picker)
        picker.confirmSelection(at: 0)
        let editor = coordinator.activeEditor
        let callEnd = NSRange(location: source.utf16.count, length: 0)
        XCTAssertTrue(editor.selectUTF16Range(callEnd))
        editor.textView.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitUntil { fixture.signature != nil }
        let hud = try XCTUnwrap(fixture.signature)
        XCTAssertFalse(hud.canBecomeKey)
        XCTAssertTrue(coordinator.window?.firstResponder === editor.textView)
        XCTAssertNotNil(hud.renderedSignature.attribute(.backgroundColor, at: 5, effectiveRange: nil))

        editor.textView.insertText(",", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitUntil {
            fixture.signature?.renderedSignature.attribute(.backgroundColor, at: 12, effectiveRange: nil) != nil
        }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: coordinator.window?.windowNumber ?? 0, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                   isARepeat: false, keyCode: 53))
        editor.textView.keyDown(with: escape)
        XCTAssertNil(fixture.signature)
        let argument = editor.selectedUTF16Range
        XCTAssertTrue(fixture.commands.execute(.signatureHelp))
        try await waitUntil { fixture.signature != nil }
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: 0, length: 0)))
        XCTAssertNil(fixture.signature)
        XCTAssertTrue(editor.selectUTF16Range(argument))
        XCTAssertTrue(fixture.commands.execute(.signatureHelp))
        try await waitUntil { fixture.signature != nil }
        editor.textView.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNil(fixture.signature)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testN6CommandsSearchInBothLanguages() {
        let english = L10n.Catalog(mode: .english)
        let chinese = L10n.Catalog(mode: .simplifiedChinese)
        XCTAssertEqual(english.keys, chinese.keys)
        let registry = CommandRegistry(present: L10n.command)
        let descriptors = LanguageSupportModule.actions.map(\.descriptor) + SourceControlModule.actions
        for id in [CommandID.documentSymbolPicker, .signatureHelp, .startLanguageServer, .stopLanguageServer,
                   .gitNextChangedFile, .gitPreviousChangedFile] {
            guard let descriptor = descriptors.first(where: { $0.id == id }) else { return XCTFail(id.rawValue) }
            XCTAssertTrue(registry.register(descriptor) {})
            for query in [english.text(descriptor.title), chinese.text(descriptor.title)] {
                XCTAssertTrue(registry.searchCommands(query: query).contains { $0.id == id })
            }
        }
    }

    @MainActor
    private struct InterfaceTimeout: Error {}

    @MainActor
    private func waitUntil(details: () -> String = { "" }, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(7)
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for interface state. \(details())", file: file, line: line)
                throw InterfaceTimeout()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private final class Fixture {
        private let id = "N6LanguageInterfaceTests.\(UUID())"
        private let defaults: UserDefaults
        let directory: URL
        let commands = CommandRegistry()
        let coordinator: WindowCoordinator

        var picker: QuickOpenPanel? { coordinator.window?.childWindows?.compactMap { $0 as? QuickOpenPanel }.first }
        var signature: SignatureHelpPanel? {
            coordinator.window?.childWindows?.compactMap { $0 as? SignatureHelpPanel }.first
        }
        var serverMethods: [String] {
            let log = try? String(contentsOf: directory.appendingPathComponent("lsp-events"), encoding: .utf8)
            return log?.split(whereSeparator: \.isNewline).map(String.init) ?? []
        }
        var serverPID: Int32? {
            let value = try? String(contentsOf: directory.appendingPathComponent("lsp-pid"), encoding: .utf8)
            return value.flatMap(Int32.init)
        }

        func serverExited(_ pid: Int32) -> Bool {
            kill(pid, 0) == -1 && errno == ESRCH
        }

        init() throws {
            _ = NSApplication.shared
            defaults = try XCTUnwrap(UserDefaults(suiteName: id))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            coordinator = WindowCoordinator(commands: commands, defaults: defaults)
            coordinator.settings.setEnabled(false, for: .sourceControl)
            coordinator.window?.setContentSize(NSSize(width: 1100, height: 700))
            coordinator.window?.makeKeyAndOrderFront(nil)
            coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        }

        func open(_ name: String, source: String, inNewTab: Bool = false) throws {
            let file = directory.appendingPathComponent(name)
            try source.write(to: file, atomically: true, encoding: .utf8)
            coordinator.openFile(file, inNewTab: inNewTab)
            _ = coordinator.activeEditor.view
        }

        func activateLanguageModule(idleTimeout: TimeInterval, mode: LSPStartupMode = .onDemand) async throws
            -> (LanguageSupportModule, ModuleSettingsStore) {
            let moduleDefaults = try XCTUnwrap(UserDefaults(suiteName: id + ".direct"))
            let settings = ModuleSettingsStore(defaults: moduleDefaults, events: coordinator.events)
            settings.lspStartupMode = mode
            settings.languageServerConfigurations = coordinator.settings.languageServerConfigurations
            let module = LanguageSupportModule(
                editor: { [weak coordinator] in coordinator?.activeEditor }, window: nil, settings: settings,
                isEditorVisible: { true }, navigate: { _ in }, revealPanel: {},
                isPanelVisible: { false }, isSymbolInspectorVisible: { false }, updateSymbol: { _ in },
                updateDiagnostics: { _, _, _, _ in }, idleTimeout: idleTimeout)
            try await module.activate(context: ModuleContext(
                workspace: coordinator.workspace, documents: coordinator.documents, commands: commands,
                panels: PanelRegistry(), events: coordinator.events))
            return (module, settings)
        }

        func close() {
            coordinator.window?.close()
            defaults.removePersistentDomain(forName: id)
            defaults.removePersistentDomain(forName: id + ".direct")
            try? FileManager.default.removeItem(at: directory)
        }

        func installServer(definitionLines: [Int] = []) throws -> URL {
            let tool = directory.appendingPathComponent("mock-lsp")
            try #"""
                #!/usr/bin/python3
                import json, os, sys
                from pathlib import Path
                log = Path(__file__).with_name("lsp-events")
                disconnect = Path(__file__).with_name("lsp-disconnect-once")
                Path(__file__).with_name("lsp-pid").write_text(str(os.getpid()))
                source, sink = sys.stdin.buffer, sys.stdout.buffer
                pos = lambda line, char: {"line": line, "character": char}
                span = lambda start, end: {"start": start, "end": end}
                def send(message):
                    value = json.dumps({"jsonrpc": "2.0", **message}).encode()
                    sink.write(("Content-Length: %s\r\n\r\n" % len(value)).encode() + value)
                    sink.flush()

                while True:
                    header = source.readline()
                    if not header:
                        break
                    length = int(header.split(b":", 1)[1])
                    while source.readline().strip():
                        pass
                    request = json.loads(source.read(length))
                    method = request.get("method")
                    if method:
                        with log.open("a") as events:
                            events.write(method + "\n")
                    if method == "exit":
                        break
                    if method == "initialized" and disconnect.exists():
                        disconnect.unlink()
                        break
                    if method == "textDocument/didOpen":
                        document = request["params"]["textDocument"]
                        send({"method": "textDocument/publishDiagnostics", "params": {"uri": document["uri"],
                            "version": document["version"], "diagnostics": [{"range": span(pos(0,4), pos(0,12)),
                            "severity": 1, "message": "mock error"}]}})
                    if "id" not in request:
                        continue
                    result = None
                    if method == "initialize":
                        result = {"capabilities": {"textDocumentSync": 1, "documentSymbolProvider": True,
                            "hoverProvider": True, "inlayHintProvider": True, "definitionProvider": True,
                            "semanticTokensProvider": {"legend": {"tokenTypes": ["class"], "tokenModifiers": []}, "full": True},
                            "signatureHelpProvider": {"triggerCharacters": ["(", ","], "retriggerCharacters": [","]}}}
                    elif method == "textDocument/definition":
                        if request["params"]["position"]["line"] in \#(definitionLines):
                            result = {"uri": Path(__file__).with_name("definitions.py").as_uri(),
                                "range": span(pos(0,4), pos(0,10))}
                    elif method == "textDocument/documentSymbol":
                        result = [{"name": "Server symbol", "kind": 12, "range": span(pos(0,0), pos(1,13)),
                            "selectionRange": span(pos(0,4), pos(0,14))}]
                    elif method == "textDocument/signatureHelp":
                        context = request["params"]["context"]
                        active = int(context.get("triggerCharacter") == ",")
                        result = {"signatures": [{"label": "call(first, second)",
                            "parameters": [{"label": [5,10]}, {"label": "second"}]}], "activeParameter": active}
                    elif method == "textDocument/semanticTokens/full":
                        result = {"data": [0, 4, 8, 0, 0]}
                    elif method == "textDocument/inlayHint":
                        result = [{"position": pos(0, 4), "label": "mock hint"}]
                    send({"id": request["id"], "result": result})
                """#.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            return tool
        }
    }
}
