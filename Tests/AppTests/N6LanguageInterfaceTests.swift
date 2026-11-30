@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginLanguageSupport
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
    func testRoutedServerSymbolsAndNonStealingSignatureHelp() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let executable = try fixture.installServer()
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
        for id in [CommandID.documentSymbolPicker, .signatureHelp, .gitNextChangedFile, .gitPreviousChangedFile] {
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

        func open(_ name: String, source: String) throws {
            let file = directory.appendingPathComponent(name)
            try source.write(to: file, atomically: true, encoding: .utf8)
            coordinator.openFile(file, inNewTab: false)
            _ = coordinator.activeEditor.view
        }

        func close() {
            coordinator.window?.close()
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }

        func installServer() throws -> URL {
            let tool = directory.appendingPathComponent("mock-lsp")
            try #"""
                #!/usr/bin/python3
                import json, sys
                source, sink = sys.stdin.buffer, sys.stdout.buffer
                pos = lambda line, char: {"line": line, "character": char}
                span = lambda start, end: {"start": start, "end": end}
                while True:
                    header = source.readline()
                    if not header:
                        break
                    length = int(header.split(b":", 1)[1])
                    while source.readline().strip():
                        pass
                    request = json.loads(source.read(length))
                    method = request.get("method")
                    if method == "exit":
                        break
                    if "id" not in request:
                        continue
                    result = None
                    if method == "initialize":
                        result = {"capabilities": {"textDocumentSync": 1, "documentSymbolProvider": True,
                            "signatureHelpProvider": {"triggerCharacters": ["(", ","], "retriggerCharacters": [","]}}}
                    elif method == "textDocument/documentSymbol":
                        result = [{"name": "Server symbol", "kind": 12, "range": span(pos(0,0), pos(1,13)),
                            "selectionRange": span(pos(0,4), pos(0,14))}]
                    elif method == "textDocument/signatureHelp":
                        context = request["params"]["context"]
                        active = int(context.get("triggerCharacter") == ",")
                        result = {"signatures": [{"label": "call(first, second)",
                            "parameters": [{"label": [5,10]}, {"label": "second"}]}], "activeParameter": active}
                    value = json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}).encode()
                    sink.write(("Content-Length: %s\r\n\r\n" % len(value)).encode() + value)
                    sink.flush()
                """#.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            return tool
        }
    }
}
