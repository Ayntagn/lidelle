@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginMediaPreview
import AppKit
import LiteEditCore
@testable import LiteEditApp
@testable import LiteEditEditor
import XCTest

@MainActor
final class StructuredInspectionTests: XCTestCase {
    func testJSONCommandsApplySingleUndoInSharedPanesWithEditorConfig() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let url = fixture.directory.appendingPathComponent("data.json")
        let original = #" { "z": 1.00, "z": 9007199254740993 } "#
        try original.write(to: url, atomically: true, encoding: .utf8)
        try "root = true\n[*.json]\nindent_style = space\nindent_size = 3\n"
            .write(to: fixture.directory.appendingPathComponent(".editorconfig"), atomically: true, encoding: .utf8)

        let coordinator = fixture.coordinator
        coordinator.openFile(url)
        let first = coordinator.activeEditor
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let second = coordinator.activeEditor
        XCTAssertFalse(first === second)
        let cases: [(CommandID, String)] = [
            (.prettyPrintJSON, "{\n   \"z\": 1.00,\n   \"z\": 9007199254740993\n}"),
            (.minifyJSON, #"{"z":1.00,"z":9007199254740993}"#),
        ]
        for (command, output) in cases {
            XCTAssertTrue(fixture.commands.execute(command))
            await (try XCTUnwrap(coordinator.formatTask)).value
            XCTAssertEqual(first.displayedText, output)
            XCTAssertEqual(second.displayedText, output)
            first.textView.undoManager?.undo()
            XCTAssertEqual(first.displayedText, original)
            XCTAssertEqual(second.displayedText, original)
        }
    }

    func testJSONInvalidSyntaxLogsLocationAndKeepsBuffer() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let url = fixture.directory.appendingPathComponent("bad.json")
        let original = "[\n  01\n]"
        try original.write(to: url, atomically: true, encoding: .utf8)
        fixture.coordinator.openFile(url)
        XCTAssertTrue(fixture.commands.execute(.minifyJSON))
        await (try XCTUnwrap(fixture.coordinator.formatTask)).value
        XCTAssertEqual(fixture.coordinator.activeEditor.displayedText, original)
        XCTAssertTrue(fixture.coordinator.drawerActivityMessages.contains {
            $0.contains(L10n.format("Invalid JSON at line %ld, column %ld. %@", 2, 4,
                                     L10n.text("Unexpected character in JSON number.")))
        })
        XCTAssertFalse(fixture.coordinator.activeEditor.textView.undoManager?.canUndo ?? true)
    }

    func testTablePreviewAndSourceButtonsRoundTripUnsavedTSV() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let url = fixture.directory.appendingPathComponent("items.tsv")
        let original = "name\tvalue\r\nfirst\t42\r\n"
        try original.write(to: url, atomically: true, encoding: .utf8)

        coordinator.openFile(url)
        try await eventually { coordinator.activeMediaPreview?.tablePreview != nil }
        let preview = try XCTUnwrap(coordinator.activeMediaPreview)
        XCTAssertTrue(coordinator.showsMediaPreview)
        XCTAssertFalse(coordinator.canSaveCurrentDocument)
        XCTAssertEqual(preview.tablePreview?.table.numberOfRows, 2)
        let table = try XCTUnwrap(preview.tablePreview)
        let baselineHeight = table.table.rowHeight
        coordinator.zoomView(.inwards)
        XCTAssertGreaterThan(table.table.rowHeight, baselineHeight)
        let zoomedCell = table.tableView(table.table, viewFor: table.table.tableColumns[1], row: 0) as? NSTextField
        XCTAssertEqual(zoomedCell?.font?.pointSize, 13)
        coordinator.zoomView(.actualSize)
        let sourceButton = try XCTUnwrap(button(named: "Open Source", in: preview.view))
        sourceButton.performClick(nil)
        XCTAssertTrue(coordinator.activeEditor.isDocumentEditable)
        XCTAssertEqual(coordinator.activeEditor.displayedText, original)
        XCTAssertNil(coordinator.activeMediaPreview)

        let first = coordinator.activeEditor
        first.textView.insertText("second\t7", replacementRange: NSRange(location: original.utf16.count, length: 0))
        let tableButton = try XCTUnwrap(button(named: "Preview Table", in: coordinator.window?.contentView))
        tableButton.performClick(nil)
        try await eventually { coordinator.activeMediaPreview?.tablePreview?.table.numberOfRows == 3 }
        let updated = try XCTUnwrap(coordinator.activeMediaPreview?.tablePreview)
        let cell = updated.tableView(updated.table, viewFor: updated.table.tableColumns[1], row: 2) as? NSTextField
        XCTAssertEqual(cell?.stringValue, "second")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    func testCSVTableVirtualizesRowsAndShowsTruncation() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let url = fixture.directory.appendingPathComponent("large.csv")
        try String(repeating: "a,b\r\n", count: 50_001).write(to: url, atomically: true, encoding: .utf8)
        coordinator.openFile(url)
        try await eventually { coordinator.activeMediaPreview?.tablePreview != nil }
        let preview = try XCTUnwrap(coordinator.activeMediaPreview?.tablePreview)
        XCTAssertEqual(preview.table.numberOfRows, 50_000)
        XCTAssertEqual(preview.table.numberOfColumns, 3)
        XCTAssertFalse(preview.truncationLabel.isHidden)
        XCTAssertNil(preview.table.view(atColumn: 2, row: 49_999, makeIfNecessary: false))
        let row = preview.tableView(preview.table, viewFor: preview.table.tableColumns[0], row: 49_999) as? NSTextField
        XCTAssertEqual(row?.stringValue, "50000")
    }

    func testTableSortPreservesSourceRowNumbersAndNativeResize() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        let url = fixture.directory.appendingPathComponent("sort.csv")
        try "z,20\na,2\nm,11\n".write(to: url, atomically: true, encoding: .utf8)
        fixture.coordinator.openFile(url)
        try await eventually { fixture.coordinator.activeMediaPreview?.tablePreview != nil }
        let preview = try XCTUnwrap(fixture.coordinator.activeMediaPreview?.tablePreview)
        let column = preview.table.tableColumns[2]
        XCTAssertTrue(column.resizingMask.contains(.userResizingMask))
        preview.table.sortDescriptors = [try XCTUnwrap(column.sortDescriptorPrototype)]
        let rowNumber = preview.table.tableColumns[0]
        try await eventually {
            let cell = preview.tableView(preview.table, viewFor: rowNumber, row: 0) as? NSTextField
            return cell?.stringValue == "2"
        }
        let last = preview.tableView(preview.table, viewFor: column, row: 2) as? NSTextField
        XCTAssertEqual(last?.stringValue, "20")
    }

    private struct Fixture {
        let coordinator: WindowCoordinator
        let commands: CommandRegistry
        let directory: URL
        let defaults: UserDefaults
        let suite: String

        @MainActor func close() {
            coordinator.window?.close()
            coordinator.deactivateSidebarModules()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeFixture() throws -> Fixture {
        _ = NSApplication.shared
        let suite = "StructuredInspectionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        coordinator.settings.setEnabled(false, for: .languageSupport)
        coordinator.settings.setEnabled(false, for: .sourceControl)
        coordinator.window?.setContentSize(NSSize(width: 1120, height: 740))
        coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        return .init(coordinator: coordinator, commands: commands, directory: directory, defaults: defaults, suite: suite)
    }

    private func button(named title: String, in root: NSView?) -> NSButton? {
        guard let root else { return nil }
        if let button = root as? NSButton, !button.isHidden, button.title == L10n.text(title) { return button }
        return root.subviews.lazy.compactMap { self.button(named: title, in: $0) }.first
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Preview did not finish mounting")
    }
}
