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
        window.makeKeyAndOrderFront(nil)
        coordinator.showFind()
        window.contentView?.layoutSubtreeIfNeeded()
        let find = try XCTUnwrap(coordinator.findBar)
        find.searchField.stringValue = #"item-(\d+)"#
        find.replaceField.stringValue = "id=$1"
        try sendFindKey("r", code: 15, modifiers: [.option, .command], to: window)
        try sendFindKey("\r", code: 36, to: window)
        try sendFindKey("f", code: 3, modifiers: [.option, .command], to: window)
        XCTAssertFalse(find.replaceField.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(window.firstResponder === find.replaceField.currentEditor())
        try sendFindKey("\r", code: 36, to: window)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 item-20 item-30")
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 6, length: 7))
        try sendFindKey("\r", code: 36, modifiers: .command, to: window)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 id=20 id=30")
        find.searchField.stringValue = "["
        try sendFindKey("\r", code: 36, modifiers: .command, to: window)
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 id=20 id=30")
        try sendFindKey("\u{1b}", code: 53, to: window)
        XCTAssertFalse(coordinator.workspaceVC.isFindVisible)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isDescendant(of: coordinator.activeEditor.view))
        try XCTUnwrap(editor.undoManager).undo()
        XCTAssertEqual(coordinator.documents.activeDocument?.content, "id=10 item-20 item-30")
    }

    @MainActor
    func testFindHUDShowsOrdinalAndTogglesCaseFromTheFieldEditor() async throws {
        _ = NSApplication.shared
        let domain = "FindOrdinal.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain + ".txt")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        try "cat CAT cat".write(to: file, atomically: true, encoding: .utf8)
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 720))
        coordinator.openFile(file)
        window.makeKeyAndOrderFront(nil)
        coordinator.showFind()
        window.contentView?.layoutSubtreeIfNeeded()
        let find = try XCTUnwrap(coordinator.findBar)
        let buttons = find.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
        XCTAssertLessThanOrEqual(buttons.count, 2)
        let input = try XCTUnwrap(find.searchField.currentEditor() as? NSTextView)
        input.insertText("cat", replacementRange: input.selectedRange())
        XCTAssertTrue(findHUDLabels(in: find).contains("0/3"))

        try sendFindKey("c", code: 8, modifiers: [.option, .command], to: window)
        XCTAssertTrue(findHUDLabels(in: find).contains("0/2"))
        try sendFindKey("\r", code: 36, to: window)
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 0, length: 3))
        XCTAssertTrue(findHUDLabels(in: find).contains("1/2"))
        try sendFindKey("\r", code: 36, modifiers: .shift, to: window)
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 8, length: 3))
        XCTAssertTrue(findHUDLabels(in: find).contains("2/2"))
        try sendFindKey("\r", code: 36, to: window)
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 0, length: 3))
        XCTAssertTrue(window.firstResponder === input)

        try sendFindKey("f", code: 3, modifiers: [.option, .command], to: window)
        XCTAssertTrue(window.firstResponder === find.replaceField.currentEditor())
        try sendFindKey("f", code: 3, modifiers: [.option, .command], to: window)
        XCTAssertTrue(find.replaceField.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(window.firstResponder === find.searchField.currentEditor())
    }

    @MainActor
    func testFindHUDUpdatesAfterTheEditorSelectionAndDocumentChange() async throws {
        _ = NSApplication.shared
        let domain = "FindEditorChanges.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        coordinator.documents.updateContent(id: document.id, content: "aaa aaa")
        coordinator.showFind()
        let find = try XCTUnwrap(coordinator.findBar)
        find.searchField.stringValue = "aa"
        try sendFindKey("\r", code: 36, modifiers: .shift, to: window)
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range, NSRange(location: 4, length: 2))
        XCTAssertTrue(findHUDLabels(in: find).contains("2/2"))

        XCTAssertTrue(coordinator.activeEditor.selectUTF16Range(NSRange(location: 3, length: 0)))
        XCTAssertTrue(findHUDLabels(in: find).contains("0/2"))
        coordinator.documents.updateContent(id: document.id, content: "aaa aaa aaa")
        let deadline = ContinuousClock.now + .seconds(2)
        while !findHUDLabels(in: find).contains("0/3"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(findHUDLabels(in: find).contains("0/3"))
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
        find.toggleReplacement()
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
    private func sendFindKey(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
                             to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, characters: characters,
                                                 charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApp.sendEvent(event)
    }

    @MainActor
    private func findHUDLabels(in view: NSView) -> [String] {
        guard !view.isHidden else { return [] }
        return (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap { findHUDLabels(in: $0) }
    }

    @MainActor
    private func ancestors(of view: NSView) -> [NSView] {
        guard let parent = view.superview else { return [] }
        return [parent] + ancestors(of: parent)
    }
}
