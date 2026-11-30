@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginSourceControl
import AppKit
import Foundation
@testable import LiteEditApp
import LiteEditCore
@testable import LiteEditEditor
import LiteEditGit
import XCTest

final class GitViewportChangesTests: XCTestCase {
    @MainActor
    func testSourceControlGutterDecorationIsRemovedWhenPluginIsDisabled() async throws {
        _ = NSApplication.shared
        let suite = "GitViewportWindow-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = GitCommandRunner()
        _ = try await runner.run(["init", "-q"], cwd: folder)
        let file = folder.appendingPathComponent("tracked.txt")
        try "first\nold\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await runner.run(["add", "--", "tracked.txt"], cwd: folder)
        try "first\nnew\n".write(to: file, atomically: true, encoding: .utf8)
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { coordinator.deactivateSidebarModules(); coordinator.window?.close() }

        coordinator.openFile(file)
        for _ in 0..<150 where coordinator.activeEditor.lineNumbers?.hasLineChange(on: 2) != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(coordinator.activeEditor.lineNumbers?.hasLineChange(on: 2) == true)

        coordinator.settings.setEnabled(false, for: .sourceControl)
        XCTAssertFalse(coordinator.activeEditor.lineNumbers?.hasLineChange(on: 2) == true)
    }

    @MainActor
    func testDebouncedRefreshDiscardsEarlierRevisionAndClearsAfterStaging() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GitViewport-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = GitCommandRunner()
        _ = try await runner.run(["init", "-q"], cwd: folder)
        let discovered = try await GitRepository.discover(at: folder)
        let repository = try XCTUnwrap(discovered)
        let url = folder.appendingPathComponent("tracked [file].txt")
        try "first\nold\n".write(to: url, atomically: true, encoding: .utf8)
        try await repository.stageAll()
        var document = try Document.open(url: url)
        let pipeline = GitViewportChanges()
        defer { pipeline.update([]) }

        let fresh = expectation(description: "latest revision")
        fresh.assertForOverFulfill = false
        pipeline.onSnapshot = { key, markers in
            XCTAssertEqual(key.revision, 1)
            XCTAssertEqual(markers, [.init(line: 2, endLine: 2, kind: .modified)])
            fresh.fulfill()
        }
        pipeline.update([document])
        document.updateContent("first\nnew\n")
        try document.save()
        pipeline.update([document])
        await fulfillment(of: [fresh], timeout: 3)

        let staged = expectation(description: "clear staged changes")
        staged.assertForOverFulfill = false
        pipeline.onSnapshot = { _, markers in
            if markers.isEmpty { staged.fulfill() }
        }
        try await repository.stageAll()
        pipeline.update([document], force: true)
        await fulfillment(of: [staged], timeout: 3)
    }
}
