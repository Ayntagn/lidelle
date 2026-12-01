import AppKit
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

@MainActor
final class LazyWorkspaceChromeTests: XCTestCase {
    func testRestoredFileKeepsWelcomeFindInspectorAndDrawerColdUntilOpened() async throws {
        try await withSession { defaults, file in
            let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
            defer { coordinator.window?.close() }
            let window = try XCTUnwrap(coordinator.window)
            let workspace = try XCTUnwrap(coordinator.workspaceVC)
            let inspectorHost = coordinator.inspectorItem.viewController
            let drawerHost = workspace.drawerItem.viewController
            XCTAssertFalse(coordinator.showsWelcome)
            coordinator.showStartupWindow()
            XCTAssertFalse(window.isVisible)
            for _ in 0..<100 where !coordinator.hasRestoredSession { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(coordinator.documents.activeDocument?.fileURL, file)
            XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 2, length: 0))
            XCTAssertFalse(coordinator.showsWelcome)
            XCTAssertNil(coordinator.findBar)
            XCTAssertNil(workspace.findSurface)
            XCTAssertFalse(inspectorHost is InspectorViewController)
            XCTAssertFalse(drawerHost is BottomDrawerViewController)
            XCTAssertTrue(inspectorHost.children.isEmpty)
            XCTAssertTrue(drawerHost.children.isEmpty)
            coordinator.logActivity("Buffered activity")
            XCTAssertTrue(drawerHost.children.isEmpty)

            coordinator.showFind()
            let find = try XCTUnwrap(coordinator.findBar)
            find.searchField.stringValue = "needle"
            find.replaceField.stringValue = "replacement"
            weak let glass: GlassSurfaceView? = workspace.findSurface
            XCTAssertNotNil(glass)
            coordinator.findBarDismissed()
            XCTAssertNil(workspace.findSurface)
            XCTAssertNil(glass?.superview)
            coordinator.showFind()
            XCTAssertEqual(coordinator.findBar?.searchField.stringValue, "needle")
            XCTAssertEqual(coordinator.findBar?.replaceField.stringValue, "replacement")

            window.setContentSize(NSSize(width: 1100, height: 720))
            window.contentView?.layoutSubtreeIfNeeded()
            let frame = window.frame
            coordinator.setInspectorVisible(true)
            coordinator.setDrawerVisible(true)
            XCTAssertTrue(inspectorHost.children.first is InspectorViewController)
            XCTAssertTrue(drawerHost.children.first is BottomDrawerViewController)
            XCTAssertEqual(coordinator.drawerVC?.activityMessages, ["Buffered activity"])
            XCTAssertTrue(coordinator.inspectorItem.viewController === inspectorHost)
            XCTAssertTrue(workspace.drawerItem.viewController === drawerHost)
            XCTAssertEqual(window.frame, frame)
        }
    }

    func testFailedRestoreMountsWelcomeAndOpeningAFileReleasesIt() async throws {
        try await withSession { defaults, file in
            let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
            defer { coordinator.window?.close() }
            let workspace = try XCTUnwrap(coordinator.workspaceVC)
            XCTAssertFalse(coordinator.showsWelcome)
            try FileManager.default.removeItem(at: file)
            weak var welcome: WelcomeView?
            autoreleasepool {
                coordinator.restoreSession()
                XCTAssertTrue(coordinator.showsWelcome)
                welcome = firstWelcome(in: workspace.view)
                XCTAssertNotNil(welcome)
                workspace.hideWelcome()
                XCTAssertNil(welcome?.superview)
            }
            for _ in 0..<20 where welcome != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(welcome)
            try "needle\n".write(to: file, atomically: true, encoding: .utf8)
            _ = try coordinator.openFileInPane(file, inNewTab: true)
            XCTAssertFalse(coordinator.showsWelcome)
        }
    }

    func testFinderOpenDuringStartupFollowsTheSavedSessionRestore() async throws {
        try await withSession { defaults, saved in
            let incoming = saved.deletingLastPathComponent().appendingPathComponent("incoming.txt")
            try "second".write(to: incoming, atomically: true, encoding: .utf8)
            let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
            let window = try XCTUnwrap(coordinator.window)
            defer { window.close() }

            coordinator.showStartupWindow()
            XCTAssertTrue(coordinator.openExternalFile(incoming))
            XCTAssertFalse(coordinator.hasRestoredSession)
            XCTAssertFalse(window.isVisible)

            for _ in 0..<100 where !window.isVisible { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(coordinator.documents.activeDocument?.fileURL, incoming)
            XCTAssertEqual(Set(coordinator.documents.documents.compactMap(\.fileURL)), [saved, incoming])
        }
    }

    private func withSession(_ body: (UserDefaults, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "LiteEdit.LazyChrome.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("sample.txt")
        try "needle\n".write(to: file, atomically: true, encoding: .utf8)
        SessionStore(defaults: defaults).save(.init(folder: nil, files: [file], activeFile: file,
                                                    cursors: [file.path: 2], windowZoomed: false))
        try await body(defaults, file)
    }

    private func firstWelcome(in view: NSView) -> WelcomeView? {
        if let welcome = view as? WelcomeView { return welcome }
        return view.subviews.lazy.compactMap { self.firstWelcome(in: $0) }.first
    }
}
