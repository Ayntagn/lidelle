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
        XCTAssertFalse(fixture.coordinator.drawerActivityMessages.contains { $0.contains("sourcekit-lsp") })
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
    func testHoverUsesLocalSymbolsUntilAnExplicitlyStartedServerIsReady() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let executable = try fixture.installServer(definitionLines: [4])
        let coordinator = fixture.coordinator
        coordinator.settings.languageServerConfigurations[.python] = .init(executablePath: executable.path)
        let source = "def local_name():\n    \"\"\"Local documentation.\"\"\"\n    return 42\n\nlocal_name()\n"
        try "def remote() -> int:\n    return 42\n".write(
            to: fixture.directory.appendingPathComponent("definitions.py"), atomically: true, encoding: .utf8)
        try fixture.open("sample.py", source: source)
        let editor = coordinator.activeEditor
        let offset = (source as NSString).range(of: "local_name", options: .backwards).location
        try await waitUntil { editor.caretScreenRect(at: offset) != nil }
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: offset, length: 0)))
        XCTAssertTrue(fixture.commands.execute(.hoverDocumentation))
        try await waitUntil(details: {
            "Card \(String(describing: editor.displayedHoverInfo)), anchor \(String(describing: editor.caretScreenRect(at: offset)))"
        }) { editor.displayedHoverInfo?.documentation == "Local documentation." }
        XCTAssertEqual(editor.displayedHoverInfo?.definitionLocations.first?.line, 1)
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertNil(fixture.serverPID)
        XCTAssertTrue(fixture.serverMethods.isEmpty)

        XCTAssertTrue(fixture.commands.execute(.startLanguageServer))
        try await waitUntil {
            coordinator.languageSupport?.activeLanguageServerStatus == "custom.python"
                && fixture.serverMethods.contains("textDocument/didOpen")
        }
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: offset, length: 0)))
        XCTAssertTrue(fixture.commands.execute(.hoverDocumentation))
        try await waitUntil(details: {
            "\(fixture.serverMethods) and card \(String(describing: editor.displayedHoverInfo))"
        }) { editor.displayedHoverInfo?.documentation == "Server documentation." }
        XCTAssertEqual(editor.displayedHoverInfo?.signature, "def remote() -> int")
        XCTAssertEqual(editor.displayedHoverInfo?.definitionLocations.first?.url.lastPathComponent, "definitions.py")
        XCTAssertTrue(fixture.serverMethods.contains("textDocument/hover"))
        XCTAssertTrue(fixture.serverMethods.contains("textDocument/definition"))
        XCTAssertEqual(fixture.serverMethods.filter { $0 == "initialize" }.count, 1)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testGoMouseDwellShowsLocalSignatureAndJumpRecordsHistory() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        coordinator.settings.lspStartupMode = .onDemand
        coordinator.settings.goplsPath = try fixture.installServer().path
        let destination = "package memberlist\n// Probe checks the peer.\nfunc Probe(peer string) {}\n"
        try destination.write(to: fixture.directory.appendingPathComponent("definition.go"), atomically: true, encoding: .utf8)
        let source = "package memberlist\nfunc use() { Probe(\"member\") }\n"
        try fixture.open("main.go", source: source)
        let editor = coordinator.activeEditor
        let call = (source as NSString).range(of: "Probe")
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: call.location + 1, length: 0)))
        try hoverMouse(at: call.location, in: editor)
        XCTAssertNil(editor.displayedHoverInfo)
        try await waitUntil { editor.displayedHoverInfo?.signature == "func Probe(peer string)" }
        XCTAssertEqual(editor.displayedHoverInfo?.documentation, "Probe checks the peer.")
        XCTAssertEqual(editor.displayedHoverInfo?.locationSummary, "definition.go:3")
        XCTAssertNil(fixture.serverPID)
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertTrue(fixture.serverMethods.isEmpty)

        try clickHoverLink("Go to Definition", shortcut: "⌃⌘J", in: editor)
        XCTAssertNil(editor.displayedHoverInfo)
        XCTAssertEqual(coordinator.documents.activeDocument?.fileURL?.lastPathComponent, "definition.go")
        XCTAssertEqual(editor.selectedUTF16Range, (destination as NSString).range(of: "Probe", options: .backwards))
        XCTAssertTrue(coordinator.navigationHistory.canGoBack)
        coordinator.navigateHistory(back: true)
        XCTAssertEqual(coordinator.documents.activeDocument?.fileURL?.lastPathComponent, "main.go")
        XCTAssertEqual(editor.selectedUTF16Range.location, call.location + 1)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testStationaryPointerEnteringAnEditorWaitsForActualMovement() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = "package sample\nfunc Probe() {}\nfunc use() { Probe() }\n"
        try fixture.open("main.go", source: source)
        let editor = fixture.coordinator.activeEditor
        let call = (source as NSString).range(of: "Probe", options: .backwards)
        try await waitUntil { editor.caretScreenRect(at: call.location) != nil }

        try hoverMouse(at: call.location, in: editor, eventType: .mouseEntered)
        try hoverMouse(at: call.location, in: editor)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertNil(editor.displayedHoverInfo)

        try hoverMouse(at: call.location + 1, in: editor)
        try await waitUntil { editor.displayedHoverInfo?.signature == "func Probe()" }
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testMouseCrossesPopoverGapAndPeekOpensTheDefinition() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.coordinator.settings.lspStartupMode = .disabled
        let source = "package sample\n// Probe checks the peer.\nfunc Probe() {}\nfunc use() { Probe() }\n"
        try fixture.open("main.go", source: source)
        let editor = fixture.coordinator.activeEditor
        let call = (source as NSString).range(of: "Probe", options: .backwards)
        let definition = NSRange(location: (source as NSString).range(of: "func Probe").location + 5, length: 5)
        try hoverMouse(at: call.location, in: editor)
        try await waitUntil { editor.displayedHoverInfo != nil }
        let card = try XCTUnwrap(editor.hoverCardView)
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let exited = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: input.window?.windowNumber ?? 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        input.mouseExited(with: exited)
        try await Task.sleep(for: .milliseconds(80))
        let entered = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: card.window?.windowNumber ?? 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        card.mouseEntered(with: entered)
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertTrue(editor.hoverCardView === card)
        card.mouseExited(with: exited)
        try hoverMouse(at: call.location, in: editor, eventType: .mouseEntered)
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertTrue(editor.hoverCardView === card)
        input.mouseExited(with: exited)
        try await waitUntil { editor.displayedHoverInfo == nil }
        try hoverMouse(at: call.location + 1, in: editor)
        try await waitUntil { editor.displayedHoverInfo != nil }
        try clickHoverLink("Peek", shortcut: "⌥⌘J", in: editor)
        XCTAssertNil(editor.displayedHoverInfo)
        try await waitUntil {
            (fixture.coordinator.reviewWindow as? ReviewWindowModule)?.panels.last?.visibleEditor?.selectedUTF16Range
                == definition
        }
        XCTAssertEqual(fixture.coordinator.documents.activeDocument?.fileURL?.lastPathComponent, "main.go")
        XCTAssertNil(fixture.coordinator.languageSupport)
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testControlCommandJJumpsToHoveredSymbolWhileCaretIsOnAnotherSymbol() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = "package sample\nfunc AtCaret() {}\nfunc Hovered() {}\nfunc use() { AtCaret(); Hovered() }\n"
        try fixture.open("main.go", source: source)
        let editor = fixture.coordinator.activeEditor
        let text = source as NSString
        let caret = text.range(of: "AtCaret", options: .backwards).location
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: caret, length: 0)))
        try hoverMouse(at: text.range(of: "Hovered", options: .backwards).location, in: editor)
        try await waitUntil { editor.displayedHoverInfo?.signature == "func Hovered()" }

        try sendDefinitionShortcut(to: XCTUnwrap(editor.view.window))

        XCTAssertEqual(editor.selectedUTF16Range, text.range(of: "Hovered"))
        XCTAssertNil(editor.displayedHoverInfo)
        XCTAssertNil(fixture.coordinator.languageSupport)
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testOptionCommandJPeeksHoveredSymbolWhilePopoverDocumentationHasFocus() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = "package sample\nfunc AtCaret() {}\n// Hovered documentation.\nfunc Hovered() {}\nfunc use() { AtCaret(); Hovered() }\n"
        try fixture.open("main.go", source: source)
        let editor = fixture.coordinator.activeEditor
        let text = source as NSString
        let caret = NSRange(location: text.range(of: "AtCaret", options: .backwards).location, length: 0)
        let definition = NSRange(location: text.range(of: "func Hovered").location + 5, length: 7)
        XCTAssertTrue(editor.selectUTF16Range(caret))
        try hoverMouse(at: text.range(of: "Hovered", options: .backwards).location, in: editor)
        try await waitUntil { editor.displayedHoverInfo?.signature == "func Hovered()" }
        let card = try XCTUnwrap(editor.hoverCardView)
        let window = try XCTUnwrap(card.window)
        let docs = try XCTUnwrap(card.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        XCTAssertTrue(window.makeFirstResponder(docs))

        try sendDefinitionShortcut(to: window, modifiers: [.option, .command])

        guard editor.displayedHoverInfo == nil else { return XCTFail("Option-Command-J kept the hover card open.") }
        try await waitUntil {
            (fixture.coordinator.reviewWindow as? ReviewWindowModule)?.panels.last?.visibleEditor?.selectedUTF16Range
                == definition
        }
        XCTAssertEqual(editor.selectedUTF16Range, caret)
        XCTAssertNil(fixture.coordinator.languageSupport)
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    func testPassiveHoverIgnoresUnknownTextAndDismissesOnTypingAndScroll() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let preamble = "package sample\nfunc Probe() {}\nfunc use() { Probe(); missingSymbol() }\n"
        let source = preamble + String(repeating: "// more\n", count: 300)
        try fixture.open("main.go", source: source)
        let editor = fixture.coordinator.activeEditor
        let call = (preamble as NSString).range(of: "Probe", options: .backwards)
        let missing = (preamble as NSString).range(of: "missingSymbol")
        try hoverMouse(at: 7, in: editor)
        try await Task.sleep(for: .milliseconds(420))
        XCTAssertNil(editor.displayedHoverInfo)
        try hoverMouse(at: missing.location, in: editor)
        try await Task.sleep(for: .milliseconds(480))
        XCTAssertNil(editor.displayedHoverInfo)

        try hoverMouse(at: call.location, in: editor)
        try await waitUntil { editor.displayedHoverInfo != nil }
        editor.textView.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNil(editor.displayedHoverInfo)
        let updatedCall = (editor.displayedText as NSString).range(of: "Probe", options: .backwards)
        try hoverMouse(at: updatedCall.location + 1, in: editor)
        try await waitUntil { editor.displayedHoverInfo != nil }
        let clip = try XCTUnwrap(editor.viewportClipView)
        clip.scroll(to: NSPoint(x: 0, y: 320))
        XCTAssertNil(editor.displayedHoverInfo)
        XCTAssertNil(fixture.coordinator.languageSupport)
        await fixture.coordinator.prepareForTermination()
    }

    @MainActor
    private func hoverMouse(at offset: Int, in editor: EditorViewController, eventType: NSEvent.EventType = .mouseMoved) throws {
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        input.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: offset, length: 1))
        let anchor = try XCTUnwrap(input.anchorRect(atUTF16Offset: offset))
        let location = input.convert(NSPoint(x: anchor.midX, y: anchor.midY), to: nil)
        let windowNumber = input.window?.windowNumber ?? 0
        if eventType == .mouseEntered {
            let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            input.mouseEntered(with: event)
        } else {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            input.mouseMoved(with: event)
        }
    }

    @MainActor
    private func clickHoverLink(_ label: String, shortcut: String, in editor: EditorViewController) throws {
        let card = try XCTUnwrap(editor.hoverCardView)
        let buttons = card.subviews.compactMap { $0 as? NSButton }
        XCTAssertFalse(buttons.contains { $0.isBordered })
        let title = L10n.text(label)
        let link = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == title || $0.title == title })
        XCTAssertEqual(link.accessibilityRole(), .link)
        XCTAssertEqual(link.attributedTitle.string, "\(title) \(shortcut)")
        XCTAssertFalse(link.frame.isEmpty)
        XCTAssertTrue(card.bounds.contains(link.frame))
        link.performClick(nil)
    }

    @MainActor
    private func sendDefinitionShortcut(to window: NSWindow, modifiers: NSEvent.ModifierFlags = [.control, .command]) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "j",
            charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38)))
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
        XCTAssertFalse(coordinator.drawerActivityMessages.contains { $0.contains("custom.python") })
        let source = "def local_name():\n    return 42\n\ncall"
        try fixture.open("sample.py", source: source)
        try await waitUntil(details: { coordinator.drawerActivityMessages.joined(separator: "\n") }) {
            coordinator.drawerActivityMessages.contains { $0.hasSuffix(L10n.text("Ready")) && $0.contains("custom.python") }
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
                    elif method == "textDocument/hover":
                        result = {"contents": {"kind": "markdown", "value": "```python\ndef remote() -> int\n```\n\n**Server documentation.**"}}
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
