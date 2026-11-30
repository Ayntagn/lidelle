@testable import LiteEditPluginAPI
@testable import LiteEditPluginExplorer
import LiteEditWorkspaceUI
import AppKit
import CoreServices
import XCTest
@testable import LiteEditApp
import LiteEditCore
import LiteEditEditor

@MainActor
final class N5WorkspaceTests: XCTestCase {
    func testExplorerCreatesDuplicatesAndRenamesTheFocusedTab() async throws {
        try await withWorkspace { coordinator, root, view in
            let folder = try coordinator.applyExplorerOperation(.newFolder(name: "Sources", in: root))
            XCTAssertTrue(coordinator.splitPane(.sideBySide))
            let focused = coordinator.editorLayout.focusedPaneID
            let file = try coordinator.applyExplorerOperation(.newFile(name: "original.txt", in: folder))
            let id = try XCTUnwrap(coordinator.activeEditor.presentedDocumentID)
            XCTAssertEqual(coordinator.editorLayout.activeDocumentID(in: focused), id)
            XCTAssertEqual(coordinator.activeEditor.displayedText, "")
            XCTAssertTrue(coordinator.activeEditor.applyTextEdits([.init(range: NSRange(), newText: "let local = 1\n")],
                to: id, revision: 0, actionName: "Edit"))
            let movedFolder = try coordinator.applyExplorerOperation(.rename(folder, name: "Moved"))
            let moved = movedFolder.appendingPathComponent(file.lastPathComponent)
            let renamed = try coordinator.applyExplorerOperation(.rename(moved, name: "renamed.swift"))
            XCTAssertEqual(coordinator.activeEditor.presentedDocumentID, id)
            XCTAssertEqual(coordinator.activeEditor.selectedLanguage, .swift)
            XCTAssertEqual(coordinator.activeEditor.displayedText, "let local = 1\n")
            XCTAssertTrue(view.focusedPane.tabBar.tabs.contains { $0.title == "renamed.swift" && $0.isModified })
            coordinator.saveDocument()
            XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "let local = 1\n")
            let copy = try coordinator.applyExplorerOperation(.duplicate(renamed, name: "copy.swift"))
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: renamed))
            XCTAssertThrowsError(try coordinator.applyExplorerOperation(.duplicate(renamed, name: "copy.swift")))
            XCTAssertEqual(coordinator.activeEditor.presentedDocumentID, id)
        }
    }

    func testWatcherReloadsCleanBuffersAndPresentsConflictActions() async throws {
        try await withWorkspace(prepare: { root in
            try "first\nsecond\nthird\n".write(to: root.appendingPathComponent("watched.txt"), atomically: true, encoding: .utf8)
        }) { coordinator, root, view in
            coordinator.settings.setEnabled(false, for: .sourceControl)
            let file = root.appendingPathComponent("watched.txt")
            coordinator.openFile(file)
            let id = try XCTUnwrap(coordinator.activeEditor.presentedDocumentID)
            let pane = view.focusedPane
            coordinator.activeEditor.goToLine(3)
            let position = coordinator.activeEditor.selectedUTF16Range.location
            @MainActor func deliverIfNeeded() {
                if !coordinator.isWatchingWorkspace {
                    // The managed test host can refuse native FSEvent streams.
                    coordinator.applyWorkspaceChanges(.init(root: root, entries: [file], documents: [file]))
                }
            }

            try "FIRST\nsecond\nthird\n".write(to: file, atomically: true, encoding: .utf8)
            deliverIfNeeded()
            try await eventually { coordinator.activeEditor.displayedText == "FIRST\nsecond\nthird\n" }
            XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range.location, position)
            XCTAssertTrue(coordinator.activeEditor.applyTextEdits([.init(range: NSRange(location: 0, length: 5), newText: "LOCAL")],
                to: id, revision: 1, actionName: "Edit"))
            try "DISK!\nsecond\nthird\n".write(to: file, atomically: true, encoding: .utf8)
            deliverIfNeeded()
            try await eventually { pane.diskBanner?.isHidden == false }
            let banner = try XCTUnwrap(pane.diskBanner)
            XCTAssertEqual(coordinator.activeEditor.displayedText, "LOCAL\nsecond\nthird\n")
            try click(.compare, in: banner)
            XCTAssertTrue(pane.showingDiff)
            let viewer = try XCTUnwrap(pane.children.compactMap { $0 as? DiffViewerViewController }.first)
            let table = try XCTUnwrap(descendants(viewer.view).compactMap { $0 as? NSTableView }.first)
            try await eventually { table.numberOfRows >= 3 }
            XCTAssertFalse(coordinator.modules.isActive(id: ModuleID.sourceControl.rawValue))
            coordinator.closeCurrentTab()
            XCTAssertFalse(pane.showingDiff)
            XCTAssertFalse(banner.isHidden)
            try click(.keep, in: banner)
            XCTAssertTrue(banner.isHidden)
            XCTAssertEqual(coordinator.activeEditor.displayedText, "LOCAL\nsecond\nthird\n")

            try "NEWER\nsecond\nthird\n".write(to: file, atomically: true, encoding: .utf8)
            deliverIfNeeded()
            try await eventually { !banner.isHidden }
            try click(.reload, in: banner)
            try await eventually { banner.isHidden && coordinator.activeEditor.displayedText == "NEWER\nsecond\nthird\n" }

            try FileManager.default.removeItem(at: file)
            deliverIfNeeded()
            try await eventually { pane.tabBar.tabs.contains { $0.title == L10n.format("%@ (Deleted)", file.lastPathComponent) } }
            XCTAssertEqual(coordinator.activeEditor.displayedText, "NEWER\nsecond\nthird\n")
            coordinator.saveDocument()
            XCTAssertTrue(banner.isHidden)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "NEWER\nsecond\nthird\n")
        }
    }

    func testWatcherDeliversCanonicalRenameWithMissingLeaf() async throws {
        try await withWorkspace { _, root, _ in
            let file = root.appendingPathComponent("watched.txt")
            let canonicalRoot = try XCTUnwrap(realpath(root.path, nil))
            defer { free(canonicalRoot) }
            let rawPath = String(cString: canonicalRoot) + "/watched.txt"
            XCTAssertFalse(FileManager.default.fileExists(atPath: rawPath))

            var changes: WorkspacePathChanges?
            let events = WorkspaceWatchEvents(root: root) { changes = $0 }
            events.queue.sync {
                events.record(path: rawPath, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed))
                events.scheduleDelivery()
            }
            try await eventually { changes?.documents == [file.standardizedFileURL] }
            XCTAssertEqual(changes?.entries, [file.standardizedFileURL])
        }
    }

    func testWatcherDeliversUnflaggedDirectoryChanges() async throws {
        try await withWorkspace(prepare: { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Nested"), withIntermediateDirectories: false)
        }) { _, root, _ in
            var changes: WorkspacePathChanges?
            let events = WorkspaceWatchEvents(root: root) { changes = $0 }
            for directory in [root, root.appendingPathComponent("Nested", isDirectory: true)] {
                changes = nil
                events.queue.sync {
                    events.record(path: directory.path, flags: 0)
                    events.scheduleDelivery()
                }
                try await eventually { changes?.requiresRescan == true }
                XCTAssertEqual(changes?.root, root.standardizedFileURL)
            }
        }
    }

    func testExplorerMoveToTrashMarksOpenBufferDeleted() async throws {
        try await withWorkspace { coordinator, root, view in
            let file = try coordinator.applyExplorerOperation(.newFile(name: "LiteEdit-\(UUID().uuidString).txt", in: root))
            let id = try XCTUnwrap(coordinator.activeEditor.presentedDocumentID)
            XCTAssertTrue(coordinator.activeEditor.applyTextEdits([.init(range: NSRange(), newText: "local edit")],
                to: id, revision: 0, actionName: "Edit"))
            let trash: URL
            do { trash = try coordinator.applyExplorerOperation(.trash(file)) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
                throw XCTSkip("The test sandbox denies access to the system Trash.")
            }
            defer { if trash != file { try? FileManager.default.removeItem(at: trash) } }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(coordinator.activeEditor.presentedDocumentID, id)
            XCTAssertEqual(coordinator.activeEditor.displayedText, "local edit")
            XCTAssertEqual(view.focusedPane.diskBanner?.isHidden, false)
        }
    }

    func testExplorerShortcutsTakePriorityOnlyInTheOutline() async throws {
        let commands = CommandRegistry(present: L10n.command)
        try await withWorkspace(commands: commands) { coordinator, root, _ in
            _ = try coordinator.applyExplorerOperation(.newFile(name: "selected.txt", in: root))
            let window = try XCTUnwrap(coordinator.window)
            let content = try XCTUnwrap(window.contentView)
            let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
            let bindings: [(ExplorerCommand, UInt16, NSEvent.ModifierFlags)] = [
                (.newFile, 45, .command), (.newFolder, 45, [.command, .shift]),
                (.rename, 36, []), (.rename, 120, []), (.duplicate, 2, .command), (.trash, 51, .command),
            ]
            var received: [ExplorerCommand] = []
            for command in Set(bindings.map(\.0)) {
                let descriptor = try XCTUnwrap(commands.descriptor(for: command.id))
                commands.unregister(command.id)
                commands.register(descriptor) { received.append(command) }
            }
            let events = try bindings.map { _, key, modifiers in
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key))
            }
            XCTAssertTrue(events.allSatisfy { !coordinator.handleExplorerShortcut($0) })
            XCTAssertTrue(window.makeFirstResponder(outline))
            XCTAssertTrue(events.allSatisfy { coordinator.handleExplorerShortcut($0) })
            XCTAssertEqual(received, bindings.map(\.0))
        }
    }

    private func withWorkspace(commands: CommandRegistry? = nil,
                               prepare: (URL) throws -> Void = { _ in },
                               _ block: (WindowCoordinator, URL, WorkspaceViewController) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LiteEdit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try prepare(root)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = WindowCoordinator(commands: commands ?? CommandRegistry(present: L10n.command), defaults: defaults)
        defer { coordinator.window?.close(); coordinator.deactivateSidebarModules() }
        let window = try XCTUnwrap(coordinator.window)
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        coordinator.openFolderDirect(root)
        try await coordinator.modules.activate(id: ModuleID.explorer.rawValue)
        coordinator.showRegisteredPanel(.explorer)
        try await block(coordinator, root, workspace)
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    private func click(_ action: DiskChangeBanner.Action, in banner: DiskChangeBanner) throws {
        let button = try XCTUnwrap(descendants(banner).compactMap { $0 as? NSButton }.first { $0.title == L10n.text(action.title) })
        button.performClick(nil)
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () -> Bool) async throws {
        let cutoff = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for the workspace to synchronize.",
                          file: file, line: line)
    }
}
