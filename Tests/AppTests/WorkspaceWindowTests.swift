@testable import LiteEditPluginAPI
@testable import LiteEditPluginMediaPreview
@testable import LiteEditPluginLanguageSupport
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
@testable import LiteEditApp
import XCTest

final class WorkspaceWindowTests: XCTestCase {
    @MainActor
    func testSavedZoomAppliesBeforeTheFirstFrame() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let autosaveKey = "NSWindow Frame MainWindow"
        let savedFrame = UserDefaults.standard.object(forKey: autosaveKey)
        UserDefaults.standard.removeObject(forKey: autosaveKey)
        defer { UserDefaults.standard.set(savedFrame, forKey: autosaveKey) }
        let sessions = SessionStore(defaults: defaults)
        sessions.save(SessionSnapshot(folder: nil, files: [], activeFile: nil, cursors: [:], windowZoomed: true))

        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true,
                                            pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frame, screen.visibleFrame)
        XCTAssertTrue(window.isZoomed)

        coordinator.restoreSession()
        coordinator.saveSession()
        XCTAssertTrue(sessions.load().windowZoomed)
    }

    @MainActor
    func testNativeSplitItemsAndToolbarToggleTheWorkspacePanes() async throws {
        _ = NSApplication.shared
        let previousAppearance = NSApp.appearance
        defer { NSApp.appearance = previousAppearance }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry()
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer { window.close() }

        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.toolbarStyle, .unified)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(split.splitViewItems.count, 3)
        XCTAssertEqual(split.splitViewItems.map(\.behavior), [.sidebar, .default, .inspector])
        XCTAssertEqual(split.splitViewItems[0].viewController.view.frame.width, 240, accuracy: 1)
        XCTAssertTrue(coordinator.isSidebarVisible)
        XCTAssertFalse(coordinator.isInspectorVisible)
        XCTAssertFalse(coordinator.isDrawerVisible)

        coordinator.settings.appearanceMode = .dark
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        coordinator.settings.appearanceMode = .light
        XCTAssertEqual(window.appearance?.name, .aqua)
        coordinator.settings.appearanceMode = .system
        XCTAssertNil(window.appearance)

        let toolbar = try XCTUnwrap(window.toolbar)
        let items = toolbar.items.compactMap { $0 as? NSTrackingSeparatorToolbarItem }
        XCTAssertEqual(items.map(\.dividerIndex), [0, 1])
        XCTAssertTrue(items.allSatisfy { $0.splitView === split.splitView })

        func press(_ label: String) throws {
            let item = try XCTUnwrap(toolbar.items.first { $0.label == L10n.text(label) })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        try press("Toggle Sidebar")
        XCTAssertFalse(coordinator.isSidebarVisible)
        try press("Toggle Sidebar")
        XCTAssertTrue(coordinator.isSidebarVisible)
        try press("Toggle Inspector")
        XCTAssertTrue(coordinator.isInspectorVisible)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.splitViewItems[2].viewController.view.frame.width, 260, accuracy: 1)
        try press("Toggle Inspector")
        XCTAssertFalse(coordinator.isInspectorVisible)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        let toggleLabels = ["Toggle Sidebar", "Toggle Inspector"].map(L10n.text)
        XCTAssertEqual(toolbar.items.map(\.label).filter(toggleLabels.contains), toggleLabels)
        workspace.statusBar.drawerButton.performClick(nil)
        XCTAssertTrue(coordinator.isDrawerVisible)
        window.contentView?.layoutSubtreeIfNeeded()
        let status = workspace.statusBar.convert(workspace.statusBar.bounds, to: workspace.view)
        let drawerView = workspace.drawerItem.viewController.view
        let drawer = drawerView.convert(drawerView.bounds, to: workspace.view)
        XCTAssertGreaterThanOrEqual(status.minY, drawer.maxY - 1)
        workspace.statusBar.drawerButton.performClick(nil)
        XCTAssertFalse(coordinator.isDrawerVisible)
        coordinator.showDiagnostics()
        XCTAssertTrue(coordinator.isDrawerVisible)
        coordinator.showDiagnostics()
        XCTAssertTrue(coordinator.isDrawerVisible)

        coordinator.toggleUtilityDrawer()
        workspace.statusBar.updateLanguageServer("gopls", errors: 1, warnings: 0)
        workspace.statusBar.diagnosticsButton.performClick(nil)
        XCTAssertTrue(coordinator.isDrawerVisible)

        coordinator.toggleSidebar()
        try await coordinator.modules.activate(id: ModuleID.languageSupport.rawValue)
        commands.execute(.showOutline)
        XCTAssertFalse(coordinator.isSidebarVisible)
        XCTAssertTrue(coordinator.isInspectorVisible)
        let inspector = try XCTUnwrap(coordinator.inspectorVC)
        XCTAssertTrue(inspector.parent === split.splitViewItems[2].viewController)
        XCTAssertEqual(inspector.section, .navigation)
        XCTAssertTrue(inspector.children.first is OutlineViewController)
        await coordinator.prepareForTermination()
    }

    @MainActor
    func testInspectorReopensWithinACompactWindow() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults,
                                            pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        let split = coordinator.splitController.splitView

        func resize(to width: CGFloat) {
            var frame = window.frame
            frame.size = coordinator.windowWillResize(window, to: NSSize(width: width, height: 500))
            window.setFrame(frame, display: false)
            window.contentView?.layoutSubtreeIfNeeded()
        }

        resize(to: 1100)
        coordinator.toggleInspector()
        split.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(coordinator.inspectorVC).view.frame.width, 260, accuracy: 1)

        // 742 pt is the combined minimum of the three panes and two dividers.
        for width: CGFloat in [800, 742] {
            resize(to: 640)
            XCTAssertFalse(coordinator.isInspectorVisible)
            resize(to: width)
            XCTAssertTrue(coordinator.isSidebarVisible)
            XCTAssertTrue(coordinator.isInspectorVisible)
            XCTAssertEqual(window.frame.width, width, accuracy: 0.01)
            XCTAssertLessThanOrEqual(split.bounds.width, width)

            let frame = window.frame
            coordinator.toggleInspector()
            XCTAssertFalse(coordinator.isInspectorVisible)
            XCTAssertEqual(window.frame, frame)
            coordinator.toggleInspector()
            XCTAssertTrue(coordinator.isInspectorVisible)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.frame, frame)
            XCTAssertLessThanOrEqual(split.bounds.width, width)
        }
    }

    @MainActor
    func testDiagnosticsReturnNavigatesToThePublishedRange() async throws {
        _ = NSApplication.shared
        let drawer = BottomDrawerViewController()
        let start = LSPPosition(line: 13, character: 7)
        let end = LSPPosition(line: 13, character: 11)
        let location = LSPLocation(uri: "file:///workspace/main.go", range: .init(start: start, end: end))
        drawer.update([.init(location: location, file: "main.go", message: "Undefined name", severity: .error)],
                      errors: 1, warnings: 0)
        var selected: LSPLocation?
        drawer.onNavigate = { selected = $0 }

        let scroll = try XCTUnwrap(drawer.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(table.numberOfRows, 1)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "\r", charactersIgnoringModifiers: "\r",
                                                 isARepeat: false, keyCode: 36))
        table.keyDown(with: enter)
        XCTAssertEqual(selected, location)
    }

    @MainActor
    func testMarkdownAndDiffUseTheMainEditorArea() async throws {
        _ = NSApplication.shared
        let events = EventBus()
        let editor = EditorViewController(documents: DocumentStore(events: events), events: events)
        let workspace = WorkspaceViewController(editor: editor, drawer: BottomDrawerViewController(),
                                                workspace: WorkspaceService(events: events))
        workspace.view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        workspace.view.layoutSubtreeIfNeeded()

        let preview = MarkdownPreviewViewController(onHide: {})
        workspace.setMarkdownPreview(preview)
        workspace.view.layoutSubtreeIfNeeded()
        let source = try XCTUnwrap(preview.parent as? NSSplitViewController)
        XCTAssertEqual(source.splitViewItems.count, 2)
        XCTAssertGreaterThan(preview.view.frame.width, 250)
        XCTAssertGreaterThan(editor.view.frame.width, 250)

        let diff = DiffViewerViewController()
        workspace.addDiff(diff)
        workspace.setDiffVisible(true)
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(source.view.isHidden)
        XCTAssertEqual(diff.view.frame.width, 700, accuracy: 1)

        workspace.removeDiff(diff)
        workspace.setDiffVisible(false)
        workspace.setMarkdownPreview(nil)
        XCTAssertFalse(source.view.isHidden)
        XCTAssertEqual(source.splitViewItems.count, 1)
        XCTAssertTrue(source.splitViewItems[0].viewController === editor)
    }

    @MainActor
    func testFindReplaceExpandsWithoutResizingTheEditorPane() async throws {
        _ = NSApplication.shared
        let events = EventBus()
        let editor = EditorViewController(documents: DocumentStore(events: events), events: events)
        let workspace = WorkspaceViewController(editor: editor, drawer: BottomDrawerViewController(),
                                                workspace: WorkspaceService(events: events))
        workspace.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        workspace.view.layoutSubtreeIfNeeded()
        let originalPaneFrame = workspace.focusedPane.view.frame
        workspace.setFindBarVisible(true)
        workspace.view.layoutSubtreeIfNeeded()
        let find = try XCTUnwrap(workspace.findBar)
        XCTAssertEqual(find.frame.height, 34, accuracy: 0.5)
        let field = find.searchField
        XCTAssertGreaterThanOrEqual(field.frame.width, 46)
        for control in field.superview?.subviews.compactMap({ $0 as? NSButton }) ?? [] {
            XCTAssertTrue(find.bounds.contains(find.convert(control.bounds, from: control)))
        }

        let expand = try XCTUnwrap(find.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
            .first { $0.toolTip == L10n.text("Toggle Replace") })
        expand.performClick(nil)
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(find.frame.height, 66, accuracy: 0.5)
        XCTAssertEqual(workspace.focusedPane.view.frame, originalPaneFrame)
        workspace.setFindBarVisible(false)
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertNil(workspace.findSurface)
        XCTAssertEqual(workspace.focusedPane.view.frame, originalPaneFrame)
    }
}
