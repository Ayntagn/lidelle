@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginLanguageSupport
import AppKit
import LiteEditCore
@testable import LiteEditEditor
@testable import LiteEditApp
import XCTest

final class ExternalFormatterTests: XCTestCase {
    @MainActor
    func testGoProviderTakesPriorityAndIdenticalOutputAddsNoUndo() async throws {
        let original = "package sample\r\n"
        let document = Document(content: original, language: .go)
        let edits = try await DocumentFormatter().edits(for: document, workspace: nil,
                                                        overrides: [.gofmt: "/nonexistent"]) {
            [.init(range: NSRange(location: 8, length: 6), newText: "other")]
        }
        XCTAssertEqual(edits.first?.newText, "other")

        let unchanged = try await DocumentFormatter().edits(for: document, workspace: nil,
                                                            overrides: [.gofmt: "/bin/cat"])
        XCTAssertTrue(unchanged.isEmpty)
    }

    @MainActor
    func testFormatCommandWorksWithoutLSPAndUndoesInBothPanes() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        XCTAssertTrue(fixture.commands.isEnabled(.formatDocument))
        XCTAssertTrue(fixture.commands.execute(PaneCommand.splitRight.descriptor.id))
        let editor = coordinator.activeEditor
        XCTAssertTrue(fixture.commands.execute(.formatDocument))
        await (try XCTUnwrap(coordinator.formatTask)).value
        XCTAssertEqual(editor.textView.string, "package result // 中文🙂\r\n")
        XCTAssertTrue(fixture.commands.execute(PaneCommand.focusPreviousPane.descriptor.id))
        let peer = coordinator.activeEditor
        XCTAssertEqual(peer.textView.string, editor.textView.string)
        peer.textView.undoManager?.undo()
        XCTAssertEqual(editor.textView.string, fixture.original)
        XCTAssertEqual(peer.textView.string, fixture.original)
    }

    @MainActor
    func testChangedRevisionDiscardsOutputAndFailedToolLogsStderr() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let editor = coordinator.activeEditor
        let pending = try XCTUnwrap(coordinator.formatCurrentDocument())
        editor.textView.insertText("// edit", replacementRange: NSRange(location: 0, length: 0))
        let changed = editor.textView.string
        await pending.value
        XCTAssertEqual(editor.textView.string, changed)

        let tool = fixture.directory.appendingPathComponent("mock-format")
        try "#!/bin/sh\nprintf 'fixture formatter error' >&2\nexit 7\n".write(to: tool, atomically: false, encoding: .utf8)
        let failed = try XCTUnwrap(coordinator.formatCurrentDocument())
        await failed.value
        XCTAssertEqual(editor.textView.string, changed)
        XCTAssertTrue(coordinator.drawerVC.activityMessages.contains {
            $0.contains("source.go") && $0.contains(L10n.format("Formatter exited with status %d.", Int32(7))) && $0.contains("fixture formatter error")
        })
    }

    private struct Fixture {
        let coordinator: WindowCoordinator
        let commands: CommandRegistry
        let directory: URL
        let suite: String
        let original: String

        @MainActor func close() {
            coordinator.window?.close()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    private func makeFixture() throws -> Fixture {
        _ = NSApplication.shared
        let suite = "ExternalFormatterTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("source.go")
        let original = "package original // 中文🙂\r\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let tool = directory.appendingPathComponent("mock-format")
        try "#!/bin/sh\n/bin/cat >/dev/null\nprintf 'package result // 中文🙂\\n'\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        coordinator.settings.setEnabled(false, for: .languageSupport)
        coordinator.settings.setEnabled(false, for: .sourceControl)
        coordinator.settings.formatterOverrides = [.gofmt: tool.path]
        coordinator.window?.setContentSize(NSSize(width: 1120, height: 740))
        coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        coordinator.openFile(file)
        _ = coordinator.activeEditor.view
        return .init(coordinator: coordinator, commands: commands, directory: directory, suite: suite, original: original)
    }
}
