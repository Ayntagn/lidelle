@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
import LiteEditPluginSourceControl
import AppKit
@testable import LiteEditApp
import LiteEditCore
import LiteEditGit
import XCTest

final class InlineBlameLensTests: XCTestCase {
    @MainActor
    func testOptInAndCommitCommandUseFreshAttribution() async throws {
        _ = NSApplication.shared
        let suite = "InlineBlame-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = GitCommandRunner()
        _ = try await runner.run(["init", "-q"], cwd: root)
        _ = try await runner.run(["config", "user.name", "Blame Fixture"], cwd: root)
        _ = try await runner.run(["config", "user.email", "blame@example.invalid"], cwd: root)
        let url = root.appendingPathComponent("lines.txt")
        try "first line\nlast line\n".write(to: url, atomically: true, encoding: .utf8)
        let discovered = try await GitRepository.discover(at: root, runner: runner)
        let repository = try XCTUnwrap(discovered)
        try await repository.stageAll()
        try await repository.commit(message: "First revision")

        let commands = CommandRegistry(present: L10n.command)
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        defer { coordinator.window?.close(); coordinator.deactivateSidebarModules() }
        coordinator.openFile(url)
        XCTAssertFalse(coordinator.settings.inlineBlameEnabled)
        XCTAssertFalse(commands.isEnabled(.inspectInlineBlame))
        XCTAssertTrue(commands.searchCommands(query: "切换行内 Git 追溯").contains { $0.id == .toggleInlineBlame })
        XCTAssertTrue(commands.execute(.toggleInlineBlame))
        for _ in 0..<150 where !commands.isEnabled(.inspectInlineBlame) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(commands.isEnabled(.inspectInlineBlame))

        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        coordinator.documents.updateContent(id: document.id, content: "edited first\nlast line\n")
        XCTAssertFalse(commands.isEnabled(.inspectInlineBlame))
        XCTAssertTrue(coordinator.activeEditor.selectUTF16Range(NSRange(location: 14, length: 0)))
        for _ in 0..<150 where !commands.isEnabled(.inspectInlineBlame) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(commands.isEnabled(.inspectInlineBlame), "An unchanged line remains attributable after an unsaved edit")
        XCTAssertTrue(commands.execute(.inspectInlineBlame))
        for _ in 0..<150 where !coordinator.workspaceVC.focusedPane.showingDiff {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(coordinator.workspaceVC.focusedPane.showingDiff)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "edited first\nlast line\n")
        XCTAssertTrue(ModuleSettingsStore(defaults: defaults).inlineBlameEnabled)
        XCTAssertTrue(commands.execute(.toggleInlineBlame))
        XCTAssertFalse(ModuleSettingsStore(defaults: defaults).inlineBlameEnabled)
    }
}
