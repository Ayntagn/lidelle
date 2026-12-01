import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

extension RealScenarioUITests {
    @MainActor
    func testFindHUDRegexOptionControlsReplaceAndReplaceAll() async throws {
        _ = NSApplication.shared
        let domain = "FindRegex.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain + ".txt")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        try "item-10 item-20 item-30".write(to: file, atomically: true, encoding: .utf8)
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 720))
        window.contentView?.layoutSubtreeIfNeeded()
        coordinator.openFile(file)
        coordinator.showFind()
        window.contentView?.layoutSubtreeIfNeeded()
        let find = try XCTUnwrap(coordinator.findBar)
        try button(L10n.text("Regular Expression"), in: find).performClick(nil)
        try button(L10n.text("Toggle Replace"), in: find).performClick(nil)
        find.searchField.stringValue = #"item-(\d+)"#
        find.replaceField.stringValue = "id=$1"
        try button(L10n.text("Next Match"), in: find).performClick(nil)
        try button(L10n.text("Replace"), in: find).performClick(nil)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 item-20 item-30")
        try button(L10n.text("Replace All"), in: find).performClick(nil)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 id=20 id=30")
        find.searchField.stringValue = "["
        try button(L10n.text("Replace All"), in: find).performClick(nil)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 id=20 id=30")
    }

    @MainActor
    func testShortFindReplacementStaysBelowTheDiskBanner() async throws {
        _ = NSApplication.shared
        for mode in [AppLanguageMode.english, .simplifiedChinese] {
            try L10n.withCatalog(.init(mode: mode)) { try assertShortFindKeepsBannerUsable() }
        }
    }

    @MainActor
    private func assertShortFindKeepsBannerUsable() throws {
        let events = EventBus()
        let editor = EditorViewController(documents: DocumentStore(events: events), events: events)
        let workspace = WorkspaceViewController(editor: editor, drawer: BottomDrawerViewController(),
                                                workspace: WorkspaceService(events: events))
        workspace.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        workspace.view.layoutSubtreeIfNeeded()
        workspace.setFindBarVisible(true)
        let find = try XCTUnwrap(workspace.findBar)
        let expand = try button(L10n.text("Toggle Replace"), in: find)
        expand.performClick(nil)
        XCTAssertFalse(find.replaceField.isHiddenOrHasHiddenAncestor)

        let pane = workspace.focusedPane
        let window = makeFindWindow(width: 200, height: 120)
        defer { window.close() }
        pane.view.removeFromSuperview()
        window.contentView = pane.view
        var diskAction: DiskChangeBanner.Action?
        pane.showDiskState(.changed) { diskAction = $0 }
        pane.view.layoutSubtreeIfNeeded()
        let banner = try XCTUnwrap(pane.view.subviews.compactMap { $0 as? DiskChangeBanner }.first)
        let hud = try XCTUnwrap(workspace.findSurface)
        XCTAssertFalse(hud.frame.isEmpty)
        XCTAssertTrue(pane.view.bounds.contains(hud.frame), "\(hud.frame) in \(pane.view.bounds)")
        XCTAssertFalse(banner.frame.intersects(hud.frame), "\(banner.frame) and \(hud.frame)")
        XCTAssertFalse(find.replaceField.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(find.hasAmbiguousLayout)
        XCTAssertTrue(find.bounds.contains(find.convert(find.replaceField.bounds, from: find.replaceField)))
        let menu = try XCTUnwrap(banner.subviews.flatMap(\.subviews).compactMap { $0 as? NSPopUpButton }
            .first { !$0.isHiddenOrHasHiddenAncestor })
        let point = pane.view.convert(NSPoint(x: menu.bounds.midX, y: menu.bounds.midY), from: menu)
        XCTAssertTrue(pane.view.hitTest(point)?.isDescendant(of: banner) == true)
        let compare = try XCTUnwrap(menu.item(withTitle: L10n.text("Compare with Disk")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(compare.action), to: compare.target, from: compare))
        XCTAssertEqual(diskAction, .compare)
    }

    @MainActor
    func testFindCompositionDefersGlassSwitchAndPaneMoveThenKeepsFieldSelection() async throws {
        _ = NSApplication.shared
        let domain = "FindComposition.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 720))
        window.contentView?.layoutSubtreeIfNeeded()
        let first = coordinator.focusedPane
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let second = coordinator.focusedPane
        coordinator.showFind()
        let find = try XCTUnwrap(coordinator.findBar)
        let field = find.searchField
        field.stringValue = "探🙂needle"
        find.activate()
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let surface = try XCTUnwrap(ancestors(of: find).compactMap { $0 as? GlassSurfaceView }.first)
        let originalHost = surface.contentView.superview
        let targetMode: GlassSurfaceMode = surface.isOpaqueSurface ? .chromeGlass : .opaqueEditor
        let range = NSRange(location: 1, length: 2)
        input.setSelectedRange(range)
        input.setMarkedText("zh", selectedRange: NSRange(location: 2, length: 0), replacementRange: range)
        XCTAssertTrue(input.hasMarkedText())
        coordinator.settings.glassSurfaceMode = targetMode
        coordinator.focusPane(first.id)
        XCTAssertTrue(input.hasMarkedText())
        XCTAssertTrue(surface.contentView.superview === originalHost)
        XCTAssertTrue(surface.isDescendant(of: second.view))
        input.unmarkText()
        input.setSelectedRange(range)

        let deadline = ContinuousClock.now + .seconds(2)
        while (surface.contentView.superview === originalHost || !surface.isDescendant(of: first.view)),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(surface.isDescendant(of: first.view))
        XCTAssertEqual(surface.surfaceMode, targetMode)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            XCTAssertFalse(surface.contentView.superview === originalHost)
        }
        let restored = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === restored)
        XCTAssertEqual(restored.selectedRange(), range)
    }

    @MainActor
    func testFindCompositionSurvivesSplitAndCloseCommands() async throws {
        _ = NSApplication.shared
        let domain = "FindSplitComposition.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        resize(window, coordinator: coordinator, width: 1100, height: 720)
        coordinator.showFind()
        let field = try XCTUnwrap(coordinator.findBar).searchField
        let selection = NSRange(location: 1, length: 2)

        for count in [2, 1] {
            let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
            input.string = "探🙂needle"
            input.setMarkedText("zh", selectedRange: NSRange(location: 2, length: 0), replacementRange: selection)
            XCTAssertTrue(input.hasMarkedText())
            if count == 2 { XCTAssertTrue(coordinator.splitPane(.sideBySide)) }
            else { coordinator.closePane() }
            XCTAssertNotEqual(coordinator.editorLayout.allPanes.count, count)
            XCTAssertTrue(input.hasMarkedText())
            input.unmarkText()
            input.setSelectedRange(selection)

            let deadline = ContinuousClock.now + .seconds(2)
            while coordinator.editorLayout.allPanes.count != count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(coordinator.editorLayout.allPanes.count, count)
            let restored = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(window.firstResponder === restored)
            XCTAssertEqual(restored.selectedRange(), selection)
            XCTAssertTrue(coordinator.workspaceVC.findSurface?.isDescendant(of: coordinator.focusedPane.view) == true)
        }
    }

    @MainActor
    func testNarrowResizeRestoresPanelsByUserIntentAndMovesFocusFromCollapsedControls() async throws {
        _ = NSApplication.shared
        let domain = "NarrowCollapse.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        resize(window, coordinator: coordinator, width: 1100, height: 720)
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        let inspector = split.splitViewItems[2].viewController.view
        let field = NSTextField(string: "focused")
        field.frame = NSRect(x: 8, y: 8, width: 90, height: 24)
        inspector.addSubview(field)
        coordinator.setInspectorVisible(true)
        split.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(coordinator.isSidebarVisible)
        XCTAssertTrue(coordinator.isInspectorVisible)
        XCTAssertTrue(window.makeFirstResponder(field))

        resize(window, coordinator: coordinator, width: 640, height: 420)
        XCTAssertTrue(coordinator.isSidebarVisible)
        XCTAssertFalse(coordinator.isInspectorVisible)
        XCTAssertTrue((window.firstResponder as? NSView)?.isDescendant(of: coordinator.activeEditor.view) == true)
        resize(window, coordinator: coordinator, width: 1100, height: 720)
        XCTAssertTrue(coordinator.isInspectorVisible)
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        resize(window, coordinator: coordinator, width: 640, height: 420)
        XCTAssertFalse(coordinator.isInspectorVisible)
        coordinator.setInspectorVisible(false)
        resize(window, coordinator: coordinator, width: 1100, height: 720)
        XCTAssertFalse(coordinator.isInspectorVisible)
    }

    @MainActor
    private func resize(_ window: NSWindow, coordinator: WindowCoordinator, width: CGFloat, height: CGFloat) {
        var frame = window.frame
        frame.size = coordinator.windowWillResize(window, to: NSSize(width: width, height: height))
        window.setFrame(frame, display: false)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func makeFindWindow(width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func button(_ tip: String, in view: NSView) throws -> NSButton {
        try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.toolTip == tip })
    }

    @MainActor
    private func ancestors(of view: NSView) -> [NSView] {
        guard let parent = view.superview else { return [] }
        return [parent] + ancestors(of: parent)
    }
}
