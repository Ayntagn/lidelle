import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

@MainActor
final class LanguageServerWindowTests: XCTestCase {
    func testOpeningSupportedFilesAndUsingLocalCommandsKeepsLanguageSupportCold() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        coordinator.openFolderDirect(fixture.directory)

        let samples: [(String, String, DocumentLanguage)] = [
            ("sample.swift", "func sample() {}\n", .swift),
            ("sample.ts", "function sample() {}\n", .typescript),
            ("sample.rs", "fn sample() {}\n", .rust),
            ("sample.py", "def sample():\n    pass\n", .python),
            ("sample.go", "package original\nfunc sample() {}\n", .go),
        ]
        let server = try fixture.makeTool("language-server", script: "touch '\(fixture.serverMarker.path)'\nexit 1\n")
        coordinator.settings.languageServerConfigurations = Dictionary(uniqueKeysWithValues: samples.map {
            ($0.2, LanguageServerConfiguration(executablePath: server.path))
        })
        for (name, source, _) in samples {
            let url = try fixture.write(name, source)
            _ = try coordinator.openFileInPane(url, inNewTab: true)
            await Task.yield()
        }
        XCTAssertNil(coordinator.languageSupport)

        XCTAssertTrue(coordinator.commands.execute(.documentSymbolPicker))
        let picker = try await fixture.waitForSymbol("sample")
        picker.dismiss()
        XCTAssertNil(coordinator.languageSupport)

        let formatter = try fixture.makeTool("formatter", script: "/bin/cat >/dev/null\nprintf 'package formatted\\n'\n")
        coordinator.settings.formatterOverrides = [.gofmt: formatter.path]
        await (try XCTUnwrap(coordinator.formatCurrentDocument())).value
        XCTAssertEqual(coordinator.activeEditor.displayedText, "package formatted\n")
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.serverMarker.path))
        await coordinator.prepareForTermination()
    }

    func testStandbyBadgeStartsTheServerAndDisabledModeHidesTheBadge() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let button = coordinator.statusBar.languageServerButton
        let go = try fixture.openGoFileWithMockServer()
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, L10n.format("%@ · Standby", "gopls"))
        XCTAssertTrue(coordinator.commands.isEnabled(.startLanguageServer))
        XCTAssertFalse(coordinator.commands.isEnabled(.stopLanguageServer))

        button.performClick(nil)
        try await fixture.waitForServer()
        XCTAssertNotNil(coordinator.languageSupport)
        XCTAssertTrue(coordinator.commands.isEnabled(.stopLanguageServer), coordinator.drawerActivityMessages.joined(separator: "\n"))

        let swift = try fixture.write("sample.swift", "func sample() {}\n")
        _ = try coordinator.openFileInPane(swift, inNewTab: true)
        XCTAssertEqual(button.title, L10n.format("%@ · Standby", "sourcekit-lsp"))
        XCTAssertNil(coordinator.makeLanguageServerMenu())
        coordinator.selectTab(.document(go.id), in: coordinator.editorLayout.focusedPaneID)
        let menu = try XCTUnwrap(coordinator.makeLanguageServerMenu())
        XCTAssertEqual(menu.items.map(\.title), [L10n.format("Stop %@", "gopls"), L10n.format("Restart %@", "gopls"),
                                                L10n.text("Show Diagnostics"), L10n.text("Startup Mode")])
        let modes = try XCTUnwrap(menu.items.last?.submenu)
        XCTAssertEqual(modes.items.map(\.title), ["On Demand (Recommended)", "Automatic", "Disabled"].map(L10n.text))
        XCTAssertEqual(modes.items.map(\.state), [.on, .off, .off])
        let disable = try XCTUnwrap(modes.items.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(disable.action), to: disable.target, from: disable))

        XCTAssertEqual(coordinator.settings.lspStartupMode, .disabled)
        XCTAssertTrue(button.isHidden)
        XCTAssertFalse(coordinator.commands.execute(.startLanguageServer))
        XCTAssertFalse(coordinator.commands.execute(.goToDefinition))
        XCTAssertTrue(coordinator.commands.execute(.documentSymbolPicker))
        try await fixture.waitForSymbol("sample").dismiss()

        coordinator.settings.lspStartupMode = .onDemand
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, L10n.format("%@ · Standby", "gopls"))
        XCTAssertTrue(coordinator.commands.isEnabled(.startLanguageServer))
        XCTAssertFalse(coordinator.commands.isEnabled(.stopLanguageServer))
        await coordinator.prepareForTermination()
    }

    func testSwitchingToTheVisibleOutlineStartsTheServerButOpeningAFileDoesNot() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        coordinator.toggleInspector()
        XCTAssertTrue(coordinator.isInspectorVisible)
        let inspector = try XCTUnwrap(coordinator.inspectorVC)
        inspector.show(.navigation)
        _ = try fixture.openGoFileWithMockServer()
        coordinator.refreshInspector()
        await Task.yield()
        XCTAssertNil(coordinator.languageSupport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.serverMarker.path))

        inspector.show(.information)
        inspector.show(.navigation)
        try await fixture.waitForServer()
        XCTAssertNotNil(coordinator.languageSupport)
        await coordinator.prepareForTermination()
    }

    private struct Fixture {
        let coordinator: WindowCoordinator
        let defaults: UserDefaults
        let directory: URL
        let suite: String

        var serverMarker: URL { directory.appendingPathComponent("server-started") }

        @MainActor init() throws {
            _ = NSApplication.shared
            suite = "LanguageServerWindowTests.\(UUID())"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
            coordinator.settings.setEnabled(false, for: .sourceControl)
            coordinator.settings.setEnabled(false, for: .explorer)
            coordinator.window?.setContentSize(NSSize(width: 1120, height: 740))
            coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        }

        func write(_ name: String, _ source: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try source.write(to: url, atomically: true, encoding: .utf8)
            return url
        }

        func makeTool(_ name: String, script: String) throws -> URL {
            let url = try write(name, "#!/bin/sh\n" + script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        @MainActor func openGoFileWithMockServer() throws -> Document {
            let executable = try makeTool("gopls", script: "touch '\(serverMarker.path)'\nwhile IFS= read -r line; do :; done\n")
            coordinator.settings.goplsPath = executable.path
            let url = try write("sample.go", "package original\nfunc sample() {}\n")
            return try coordinator.openFileInPane(url, inNewTab: true)
        }

        func waitForServer() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !FileManager.default.fileExists(atPath: serverMarker.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: serverMarker.path), "The configured server was not started.")
        }

        @MainActor func waitForSymbol(_ name: String) async throws -> QuickOpenPanel {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                if let picker = coordinator.window?.childWindows?.compactMap({ $0 as? QuickOpenPanel })
                    .first(where: { $0.resultTitles.contains(name) }) { return picker }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try XCTUnwrap(nil, "The document symbol picker did not find \(name).")
        }

        @MainActor func close() {
            coordinator.window?.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
