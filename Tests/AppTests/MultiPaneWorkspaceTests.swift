@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor
@testable import LiteEditApp
import XCTest

final class MultiPaneWorkspaceTests: XCTestCase {
    @MainActor
    func testNestedSplitsPreserveEditorControllersAndTrackFocus() throws {
        let commands = CommandRegistry()
        let coordinator = try makeWorkspace(commands: commands)
        defer { coordinator.window?.close() }
        let original = coordinator.activeEditor
        XCTAssertTrue(commands.execute(PaneCommand.splitRight.descriptor.id))
        let right = coordinator.activeEditor
        XCTAssertFalse(original === right)
        XCTAssertTrue(commands.execute(PaneCommand.splitDown.descriptor.id))
        let bottom = coordinator.activeEditor
        XCTAssertFalse(right === bottom)
        XCTAssertTrue(commands.execute(PaneCommand.focusNextPane.descriptor.id))
        XCTAssertTrue(coordinator.activeEditor === original)
        XCTAssertTrue(commands.execute(PaneCommand.focusPreviousPane.descriptor.id))
        XCTAssertTrue(coordinator.activeEditor === bottom)
        XCTAssertTrue(commands.execute(PaneCommand.mergeAllPanes.descriptor.id))
        XCTAssertEqual(coordinator.editorLayout.allPanes.count, 1)
        XCTAssertTrue(coordinator.activeEditor === bottom)
    }

    @MainActor
    func testSharedDirtyTabOnlyPromptsForItsLastReference() throws {
        var prompts: [DocumentID] = []
        var decisions: [(NSApplication.ModalResponse) -> Void] = []
        let coordinator = try makeWorkspace { document, _, completion in
            prompts.append(document.id)
            decisions.append(completion)
        }
        defer { coordinator.window?.close() }
        let editor = coordinator.activeEditor
        let document = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        XCTAssertTrue(editor.applyTextEdits([.init(range: NSRange(location: 0, length: 0), newText: "Dirty")],
                                            to: document, revision: 0, actionName: "Typing"))
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        coordinator.closeCurrentTab()
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(coordinator.editorLayout.allPanes.count, 1)
        coordinator.closeCurrentTab()
        XCTAssertEqual(prompts, [document])
        try XCTUnwrap(decisions.first)(.alertThirdButtonReturn)
        XCTAssertTrue(coordinator.activeEditor === editor)
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, document)
        coordinator.closeCurrentTab()
        XCTAssertEqual(prompts, [document, document])
        try XCTUnwrap(decisions.last)(.alertSecondButtonReturn)
        XCTAssertFalse(coordinator.editorLayout.referencedDocumentIDs.contains(document))
    }

    @MainActor
    func testTabTransfersValidateTheLiveSourceAndPreserveExistingPanes() throws {
        let coordinator = try makeWorkspace()
        defer { coordinator.window?.close() }
        let left = coordinator.editorLayout.focusedPaneID
        let shared = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let right = coordinator.editorLayout.focusedPaneID
        let rightEditor = coordinator.activeEditor
        coordinator.newDocument()
        let extra = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        let drag = try XCTUnwrap(coordinator.dragPayload(for: .document(extra), in: right))
        let foreign = PaneTabDrag(workspaceToken: UUID(), sourcePaneID: right, tabID: drag.tabID, documentID: extra)
        XCTAssertFalse(coordinator.dropTab(foreign, onto: left, copy: true))
        let before = coordinator.editorLayout
        XCTAssertTrue(coordinator.dropTab(drag, onto: left, copy: true, perform: false))
        XCTAssertEqual(coordinator.editorLayout, before)
        XCTAssertTrue(coordinator.dropTab(drag, onto: left, index: 0, copy: true))
        XCTAssertEqual(coordinator.editorLayout.pane(id: left)?.tabs.map(\.documentID), [extra, shared])
        XCTAssertEqual(coordinator.editorLayout.referenceCount(for: extra), 2)
        XCTAssertTrue(coordinator.dropTab(drag, onto: left, copy: false))
        XCTAssertEqual(coordinator.editorLayout.referenceCount(for: extra), 1)
        XCTAssertFalse(coordinator.dropTab(drag, onto: right, copy: false))
        let reorder = try XCTUnwrap(coordinator.dragPayload(for: .document(extra), in: left))
        XCTAssertTrue(coordinator.dropTab(reorder, onto: left, index: 2, copy: false))
        XCTAssertEqual(coordinator.editorLayout.pane(id: left)?.tabs.map(\.documentID), [shared, extra])
        XCTAssertTrue(coordinator.dropTab(reorder, onto: right, edge: .top, copy: false))
        XCTAssertEqual(coordinator.editorLayout.allPanes.count, 3)
        XCTAssertEqual(coordinator.editorLayout.focusedDocumentID, extra)
        coordinator.focusPane(right)
        XCTAssertTrue(coordinator.activeEditor === rightEditor)
    }

    @MainActor
    func testTabStripHandlesNativeDropAndCancellationCallbacks() throws {
        let coordinator = try makeWorkspace()
        defer { coordinator.window?.close() }
        let console = try XCTUnwrap(coordinator.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(console.splitViewItems[1].viewController as? WorkspaceViewController)
        let target = coordinator.editorLayout.focusedPaneID
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        coordinator.newDocument()
        let source = coordinator.editorLayout.focusedPaneID
        let id = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        let payload = try XCTUnwrap(coordinator.dragPayload(for: .document(id), in: source))
        let bar = try XCTUnwrap(workspace.splitContainer.panes[target]?.tabBar)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([PaneTabDrag.pasteboardType], owner: nil)
        guard pasteboard.setData(try JSONEncoder().encode(payload), forType: PaneTabDrag.pasteboardType) else {
            throw XCTSkip("The environment does not provide a writable pasteboard service.")
        }
        let location = bar.convert(NSPoint(x: 60, y: bar.bounds.midY), to: nil)
        let drag = TestTabDrag(window: coordinator.window, location: location, pasteboard: pasteboard, operation: .copy)
        let before = coordinator.editorLayout
        XCTAssertEqual(bar.draggingEntered(drag), .copy)
        bar.draggingExited(drag)
        XCTAssertEqual(coordinator.editorLayout, before)
        XCTAssertEqual(bar.draggingEntered(drag), .copy)
        XCTAssertTrue(bar.prepareForDragOperation(drag))
        XCTAssertTrue(bar.performDragOperation(drag))
        XCTAssertEqual(coordinator.editorLayout.focusedPaneID, target)
        XCTAssertEqual(coordinator.editorLayout.pane(id: target)?.tabs.first?.documentID, id)
        XCTAssertEqual(coordinator.editorLayout.referenceCount(for: id), 2)
    }

    @MainActor
    func testSessionRestoresNestedPanesAndIndependentCarets() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).md")
        try "# Header\nA shared Markdown buffer\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = try makeWorkspace(defaults: defaults)
        defer { original.window?.close() }
        original.openFile(file, inNewTab: false)
        let left = original.editorLayout.focusedPaneID
        XCTAssertTrue(original.activeEditor.selectUTF16Range(NSRange(location: 2, length: 0)))
        XCTAssertTrue(original.splitPane(.sideBySide))
        await Task.yield()
        let right = original.editorLayout.focusedPaneID
        XCTAssertTrue(original.activeEditor.selectUTF16Range(NSRange(location: 13, length: 0)))
        XCTAssertTrue(original.splitPane(.stacked))
        let bottom = original.editorLayout.focusedPaneID
        XCTAssertTrue(original.activeEditor.selectUTF16Range(NSRange(location: 19, length: 0)))
        let console = try XCTUnwrap(original.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(console.splitViewItems[1].viewController as? WorkspaceViewController)
        workspace.splitContainer.onRatioChanged?([], 0.4)
        workspace.splitContainer.onRatioChanged?([1], 0.6)
        original.saveSession()

        let restored = try makeWorkspace(defaults: defaults)
        defer { restored.window?.close() }
        restored.restoreSession()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(restored.editorLayout.allPanes.map(\.id), [left, right, bottom])
        XCTAssertEqual(restored.editorLayout.focusedPaneID, bottom)
        guard case let .split(.sideBySide, rootRatio, children) = restored.editorLayout.root,
              case let .split(.stacked, nestedRatio, _) = children[1] else {
            return XCTFail("Expected the saved mixed-axis tree")
        }
        XCTAssertEqual(rootRatio, 0.4)
        XCTAssertEqual(nestedRatio, 0.6)
        let shared = try XCTUnwrap(restored.editorLayout.focusedDocumentID)
        XCTAssertEqual(restored.editorLayout.referenceCount(for: shared), 3)
        XCTAssertEqual(restored.activeEditor.selectedUTF16Range.location, 19)
        restored.focusPreviousPane()
        XCTAssertEqual(restored.activeEditor.selectedUTF16Range.location, 13)
        restored.focusPreviousPane()
        XCTAssertEqual(restored.activeEditor.selectedUTF16Range.location, 2)
    }

    @MainActor
    func testChromeFollowsFocusedPane() throws {
        let coordinator = try makeWorkspace()
        defer { coordinator.window?.close() }
        let console = try XCTUnwrap(coordinator.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(console.splitViewItems[1].viewController as? WorkspaceViewController)
        let first = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        for url in [first, second] {
            try "First line\nSecond line".write(to: url, atomically: true, encoding: .utf8)
        }
        defer { for url in [first, second] { try? FileManager.default.removeItem(at: url) } }

        coordinator.openFile(first, inNewTab: false)
        let left = coordinator.editorLayout.focusedPaneID
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        coordinator.openFile(second)
        coordinator.toggleInspector()
        let inspector = try XCTUnwrap(coordinator.inspectorVC)
        XCTAssertEqual(inspector.section, .information)
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.breadcrumbs.segmentTitles.contains(second.lastPathComponent))
        XCTAssertTrue(statusLabels(in: workspace.statusBar).contains("Markdown"))
        XCTAssertTrue(statusLabels(in: workspace.statusBar).contains("UTF-8"))
        XCTAssertTrue(labels(in: inspector.view).contains(second.path))
        coordinator.focusPane(left)
        XCTAssertTrue(workspace.breadcrumbs.segmentTitles.contains(first.lastPathComponent))
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(statusLabels(in: workspace.statusBar).contains(L10n.text("Plain Text")))
        XCTAssertTrue(labels(in: inspector.view).contains(first.path))
    }

    @MainActor
    func testSplitAvailabilityUsesTheFocusedLeafWidth() throws {
        let coordinator = try makeWorkspace()
        let window = try XCTUnwrap(coordinator.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 650, height: 680))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        XCTAssertFalse(coordinator.canSplit(.sideBySide))
        XCTAssertFalse(coordinator.splitPane(.sideBySide))
        XCTAssertTrue(coordinator.canSplit(.stacked))
        let console = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(console.splitViewItems[1].viewController as? WorkspaceViewController)
        coordinator.toggleInspector()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.splitContainer.panes.values.allSatisfy {
            $0.view.bounds.width >= SplitContainerViewController.minimumPaneSize.width
        })
    }

    @MainActor
    func testMarkdownPreviewStaysInItsPaneAndFindCountFollowsFocus() async throws {
        let coordinator = try makeWorkspace()
        defer {
            coordinator.deactivateSidebarModules()
            coordinator.window?.close()
        }
        let console = try XCTUnwrap(coordinator.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(console.splitViewItems[1].viewController as? WorkspaceViewController)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        try "# A unique match\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        coordinator.openFile(file, inNewTab: false)
        let left = coordinator.editorLayout.focusedPaneID
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let right = coordinator.editorLayout.focusedPaneID
        coordinator.toggleMarkdownPreview()
        for _ in 0..<20 where !coordinator.showsMarkdownPreview { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(coordinator.showsMarkdownPreview)
        coordinator.focusPane(left)
        XCTAssertFalse(coordinator.showsMarkdownPreview)
        XCTAssertTrue(workspace.splitContainer.panes[right]?.hasMarkdownPreview == true)
        coordinator.newDocument()
        coordinator.showFind()
        let find = try XCTUnwrap(workspace.findBar)
        find.searchField.stringValue = "unique"
        find.refreshCount()
        XCTAssertTrue(labels(in: find).contains(L10n.format("%ld matches", 0)))
        coordinator.focusPane(right)
        XCTAssertTrue(labels(in: find).contains(L10n.format("%ld match", 1)))
        XCTAssertTrue(coordinator.showsMarkdownPreview)
    }

    @MainActor
    private func labels(in view: NSView) -> [String] {
        (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap { labels(in: $0) }
    }

    @MainActor
    private func statusLabels(in statusBar: StatusBarView) -> [String] {
        (statusBar.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
    }

    @MainActor
    private func makeWorkspace(defaults: UserDefaults? = nil, commands: CommandRegistry? = nil,
                               confirmClose: WindowCoordinator.CloseConfirmation? = nil) throws -> WindowCoordinator {
        _ = NSApplication.shared
        let defaults = try XCTUnwrap(defaults ?? UserDefaults(suiteName: UUID().uuidString))
        let coordinator = WindowCoordinator(commands: commands ?? CommandRegistry(), defaults: defaults,
                                            confirmClose: confirmClose)
        coordinator.window?.setContentSize(NSSize(width: 1120, height: 740))
        coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        return coordinator
    }
}

private final class TestTabDrag: NSObject, NSDraggingInfo {
    weak var draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation
    let draggingLocation: NSPoint
    let draggingPasteboard: NSPasteboard
    let draggingSequenceNumber = 1
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(window: NSWindow?, location: NSPoint, pasteboard: NSPasteboard, operation: NSDragOperation) {
        draggingDestinationWindow = window
        draggingLocation = location
        draggingPasteboard = pasteboard
        draggingSourceOperationMask = operation
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
