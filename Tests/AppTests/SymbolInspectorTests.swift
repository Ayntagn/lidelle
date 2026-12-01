@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginLanguageSupport
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
@testable import LiteEditApp
import XCTest

final class SymbolInspectorTests: XCTestCase {
    @MainActor
    func testGoSymbolSummaryUsesHoverAndRealReferences() async throws {
        guard let gopls = await LanguageServerManager.discover(configuredPath: nil) else {
            throw XCTSkip("gopls is unavailable")
        }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LiteEdit-Inspector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "module example.com/inspector\n\ngo 1.22\n".write(
            to: folder.appendingPathComponent("go.mod"), atomically: true, encoding: .utf8)
        let source = """
            package inspector

            func greet() string { return "hello" }

            func call() string { return greet() }
            """
        let url = folder.appendingPathComponent("main.go")
        try source.write(to: url, atomically: true, encoding: .utf8)

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let events = EventBus()
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        settings.lspStartupMode = .automatic
        settings.goplsPath = try isolatedLauncher(for: gopls, in: folder).path
        let documents = DocumentStore(events: events)
        let workspace = WorkspaceService(events: events)
        let firstPaneID = documents.paneTree.focusedPaneID
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let editor = EditorViewController(documents: documents, events: events, paneID: firstPaneID,
                                          presentations: presentations)
        var peer: EditorViewController?
        let focusedEditor = { documents.paneTree.focusedPaneID == firstPaneID ? editor : peer }
        _ = editor.view
        workspace.openFolder(folder)
        _ = try documents.openFile(url: url, inNewTab: true)
        let callSite = (source as NSString).range(of: "greet", options: .backwards)
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: callSite.location + 1, length: 0)))

        let ready = expectation(description: "Go symbol details with reference count")
        let peerReady = expectation(description: "Go symbol details follow the focused pane's caret")
        let symbolsReady = expectation(description: "The breadcrumb publishes symbols while the inspector is closed")
        let breadcrumb = BreadcrumbBarView(workspace: workspace)
        breadcrumb.showDocument(documents.activeDocument)
        var inspectorVisible = false
        var result: InspectorViewController.Symbol?
        var peerResult: InspectorViewController.Symbol?
        let module = LanguageSupportModule(
            editor: focusedEditor, window: nil, settings: settings, isEditorVisible: { true },
            navigate: { _ in }, revealPanel: {},
            isPanelVisible: { false }, isSymbolInspectorVisible: { inspectorVisible },
            updateSymbol: { symbol in
                guard let symbol, symbol.referenceCount != nil else { return }
                if result == nil, documents.paneTree.focusedPaneID == firstPaneID {
                    result = symbol
                    ready.fulfill()
                } else if peerResult == nil, documents.paneTree.focusedPaneID != firstPaneID {
                    peerResult = symbol
                    peerReady.fulfill()
                }
            }, updateDocumentSymbols: { document, symbols in
                guard let document else { return }
                breadcrumb.updateSymbols(symbols, for: document, offset: focusedEditor()?.selectedUTF16Range.location ?? 0)
                if !inspectorVisible, breadcrumb.segmentTitles.last == "call" { symbolsReady.fulfill() }
            }, updateDiagnostics: { _, _, _, _ in })
        try await module.activate(context: ModuleContext(
            workspace: workspace, documents: documents, commands: CommandRegistry(),
            panels: PanelRegistry(), events: events))
        await fulfillment(of: [symbolsReady], timeout: 10)
        XCTAssertEqual(breadcrumb.segmentTitles.last, "call")
        inspectorVisible = true
        module.refreshSymbolInspection()
        await fulfillment(of: [ready], timeout: 10)

        var secondPaneID: PaneID?
        documents.updatePaneTree { tree in
            secondPaneID = tree.splitFocused(axis: .sideBySide)
            tree.focusPane(firstPaneID)
        }
        let paneID = try XCTUnwrap(secondPaneID)
        let secondEditor = EditorViewController(documents: documents, events: events, paneID: paneID,
                                                presentations: presentations)
        peer = secondEditor
        _ = secondEditor.view
        let declaration = (source as NSString).range(of: "call")
        let secondCaret = NSRange(location: declaration.location + 1, length: 0)
        XCTAssertTrue(secondEditor.selectUTF16Range(secondCaret))
        let sharedDocumentID = documents.activeDocumentID
        documents.updatePaneTree { $0.focusPane(paneID) }
        XCTAssertEqual(documents.activeDocumentID, sharedDocumentID)
        await fulfillment(of: [peerReady], timeout: 10)
        module.deactivate()
        await module.waitForShutdown()

        let symbol = try XCTUnwrap(result)
        XCTAssertEqual(symbol.name, "greet")
        XCTAssertEqual(symbol.kind, L10n.text("Function"))
        XCTAssertTrue(symbol.signature.contains("func greet() string"))
        XCTAssertEqual(symbol.referenceCount, 2)
        XCTAssertEqual(symbol.offset, callSite.location + 1)
        let peerSymbol = try XCTUnwrap(peerResult)
        XCTAssertEqual(peerSymbol.name, "call")
        XCTAssertEqual(peerSymbol.kind, L10n.text("Function"))
        XCTAssertTrue(peerSymbol.signature.contains("func call() string"))
        XCTAssertEqual(secondEditor.selectedUTF16Range, secondCaret)
        XCTAssertEqual(editor.selectedUTF16Range.location, callSite.location + 1)
    }

    private func isolatedLauncher(for gopls: URL, in workspace: URL) throws -> URL {
        let tools = workspace.appendingPathComponent(".test-tools", isDirectory: true)
        let caches = ["go-build", "go-path", "go-mod", "gopls-cache"]
        for cache in caches {
            try FileManager.default.createDirectory(at: tools.appendingPathComponent(cache), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: tools.appendingPathComponent("gopls"), withDestinationURL: gopls)
        let launcher = tools.appendingPathComponent("launch-gopls")
        try """
            #!/bin/sh
            set -eu
            tools_dir="$(dirname "$0")"
            export GOCACHE="$tools_dir/go-build" GOPATH="$tools_dir/go-path"
            export GOMODCACHE="$tools_dir/go-mod" GOPLSCACHE="$tools_dir/gopls-cache"
            export GOENV=off GOFLAGS="" GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off GOWORK=off
            exec "$tools_dir/gopls" "$@"

            """.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        return launcher
    }
}
