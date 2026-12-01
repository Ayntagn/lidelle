import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

@MainActor
final class BuiltinPluginLifecycleTests: XCTestCase {
    func testBlankWindowAndEmptyRestoreKeepBuiltinsCold() async throws {
        let (defaults, key) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: key) }
        let window = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
        defer { window.window?.close() }
        let ids: Set<ModuleID> = [.explorer, .sourceControl, .search, .languageSupport, .mediaPreview, .shell, .reviewWindow]
        XCTAssertEqual(Set(window.modules.descriptors.map(\.id)), Set(ids.map(\.rawValue)))
        XCTAssertTrue(window.modules.snapshots().allSatisfy {
            $0.kind == .builtin && $0.version == "1.0.0" && !$0.summary.isEmpty && $0.supportsIdleUnload && $0.state == .cold
        })
        XCTAssertTrue(ids.allSatisfy { !window.modules.isActive(id: $0.rawValue) })

        window.restoreSession()
        await Task.yield()
        XCTAssertTrue(ids.allSatisfy { !window.modules.isActive(id: $0.rawValue) })
        XCTAssertFalse(window.isWatchingWorkspace)
        XCTAssertNil(window.focusedPane.mediaPreview)
    }

    func testMissingPluginsKeepTheWorkspaceEditable() throws {
        let (defaults, key) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: key) }
        let commands = CommandRegistry()
        let window = WindowCoordinator(commands: commands, defaults: defaults, pluginDescriptors: { _ in [] })
        defer { window.window?.close() }

        XCTAssertTrue(window.modules.descriptors.isEmpty)
        XCTAssertFalse(commands.execute(.showSearch))
        XCTAssertFalse(window.openExternalFile(URL(fileURLWithPath: "/tmp/missing.litehandoff")))
        window.activeEditor.textView.insertText("Minimal workspace", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(window.documents.activeDocument?.content, "Minimal workspace")
        let appWindow = try XCTUnwrap(window.window)
        appWindow.setContentSize(NSSize(width: 1120, height: 740))
        appWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.splitPane(.sideBySide))
        XCTAssertEqual(window.activeEditor.displayedText, "Minimal workspace")
    }

    func testDisablingMediaUnmountsPreviewAndRestoresSavedTabAsSource() async throws {
        let (defaults, key) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let csv = root.appendingPathComponent("stock.csv")
        let text = "name,quantity\nWidget,2\n"
        try text.write(to: csv, atomically: true, encoding: .utf8)

        let window = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { window.window?.close() }
        window.openFile(csv)
        let id = ModuleID.mediaPreview.rawValue
        let plugin = try await window.modules.activate(id: id)
        XCTAssertNotNil(window.focusedPane.mediaPreview)
        window.handleMemoryPressure(critical: true)
        XCTAssertTrue(window.modules.isActive(id: id))
        window.saveSession()
        window.settings.setEnabled(false, for: .mediaPreview)
        XCTAssertFalse(window.modules.isActive(id: id))
        XCTAssertNil(window.focusedPane.mediaPreview)
        XCTAssertEqual(window.activeEditor.displayedText, text)
        XCTAssertTrue(window.canSaveCurrentDocument)

        let restored = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
        defer { restored.window?.close() }
        restored.restoreSession()
        XCTAssertEqual(restored.documents.activeDocument?.fileURL, csv)
        XCTAssertEqual(restored.activeEditor.displayedText, text)
        XCTAssertNil(restored.focusedPane.mediaPreview)
        XCTAssertFalse(restored.modules.isActive(id: id))

        window.settings.setEnabled(true, for: .mediaPreview)
        let reenabled = try await window.modules.activate(id: id)
        XCTAssertFalse(reenabled === plugin)
        XCTAssertTrue(window.canToggleTableSource)
        window.toggleTableSource(showSource: false)
        XCTAssertNotNil(window.focusedPane.mediaPreview)
    }

    private func temporaryDefaults() throws -> (UserDefaults, String) {
        _ = NSApplication.shared
        let key = UUID().uuidString
        return (try XCTUnwrap(UserDefaults(suiteName: key)), key)
    }
}
