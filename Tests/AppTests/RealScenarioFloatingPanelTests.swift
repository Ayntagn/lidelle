import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
import LiteEditPluginAPI
import LiteEditPluginLanguageSupport
import LiteEditWorkspaceUI
import XCTest
@testable import LiteEditApp

extension RealScenarioUITests {
    @MainActor
    func testQuickOpenEscapeReturnsToFindField() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer {
            window.close()
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.showWindow(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        coordinator.showFind()
        let field = try XCTUnwrap(coordinator.findBar).searchField
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.string = "🐱函数 needle"
        let selection = NSRange(location: 2, length: 2)
        editor.setSelectedRange(selection)

        coordinator.showQuickOpen()
        let picker = try XCTUnwrap(coordinator.quickOpen)
        XCTAssertTrue(picker.isVisible)
        picker.cancelOperation(nil)
        let restored = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === restored)
        XCTAssertEqual(restored.selectedRange(), selection)
    }

    @MainActor
    func testSupersedingPickerPreservesTheExplorerFilterAndDoesNotStealAcceptedFocus() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer {
            window.close()
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.showWindow(nil)
        window.setContentSize(NSSize(width: 1100, height: 720))
        try await coordinator.modules.activate(id: ModuleID.explorer.rawValue)
        coordinator.showSidebarPanel(.explorer)
        window.contentView?.layoutSubtreeIfNeeded()
        let filter = try XCTUnwrap(floatingSubviews(in: coordinator.sidebarHost).compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(window.makeFirstResponder(filter))
        let input = try XCTUnwrap(filter.currentEditor() as? NSTextView)
        input.string = "文件.swift"
        let selection = NSRange(location: 0, length: 2)
        input.setSelectedRange(selection)

        coordinator.showQuickOpen()
        let quickOpen = try XCTUnwrap(coordinator.quickOpen)
        var dismissals: [QuickOpenPanel.Dismissal] = []
        quickOpen.onDismiss = { dismissals.append($0) }
        coordinator.showCommandPalette()
        XCTAssertEqual(dismissals, [.superseded])
        let palette = try XCTUnwrap(coordinator.commandPalette)
        palette.cancelOperation(nil)
        XCTAssertTrue(FieldEditorFocus.control(in: window) === filter)
        XCTAssertEqual((filter.currentEditor() as? NSTextView)?.selectedRange(), selection)

        let accepted = CommandID("realScenario.focusDestination")
        XCTAssertTrue(coordinator.commands.register(.init(id: accepted, title: "Transfer focus to destination")) {
            coordinator.focusEditorResponder()
        })
        coordinator.showCommandPalette()
        palette.onDismiss = { dismissals.append($0) }
        let row = try XCTUnwrap(palette.resultTitles.firstIndex(of: "Transfer focus to destination"))
        palette.confirmSelection(at: row)
        XCTAssertEqual(dismissals, [.superseded, .accepted])
        let responder = try XCTUnwrap(FieldEditorFocus.control(in: window))
        XCTAssertTrue(responder.isDescendant(of: coordinator.activeEditor.view))
    }

    @MainActor
    func testLateBranchPickerCompletionCannotDismissCommandPalette() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer {
            window.close()
            defaults.removePersistentDomain(forName: suite)
        }
        let intent = try XCTUnwrap(coordinator.floatingPickers.begin(in: window))
        let (branchResults, release) = AsyncStream<[String]>.makeStream()
        let branch = Task { @MainActor in
            for await names in branchResults {
                let picker = QuickOpenPanel(relativeTo: window,
                    source: .local(placeholder: "Switch Branch", emptyMessage: "No branches") { _ in
                        names.map { .init(title: $0, detail: "", icon: .document, open: {}) }
                    })
                return coordinator.floatingPickers.present(picker, in: window, intent: intent)
            }
            return false
        }
        coordinator.showCommandPalette()
        let palette = try XCTUnwrap(coordinator.commandPalette)
        release.yield(["main", "feature/split"])
        release.finish()
        let presented = await branch.value
        XCTAssertFalse(presented)
        XCTAssertTrue(palette.isVisible)
        XCTAssertEqual(window.childWindows?.compactMap { $0 as? QuickOpenPanel }, [palette])
        palette.cancelOperation(nil)
        XCTAssertFalse(coordinator.floatingPickers.isCurrent(intent, in: window))
    }

    @MainActor
    func testPendingPickerLeavesNewlyFocusedFindFieldInPlace() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer {
            window.close()
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.focusEditorResponder()
        let intent = try XCTUnwrap(coordinator.floatingPickers.begin(in: window))
        coordinator.showFind()
        let field = try XCTUnwrap(coordinator.findBar).searchField
        XCTAssertTrue(FieldEditorFocus.control(in: window) === field)
        let picker = QuickOpenPanel(relativeTo: window, source: .commands(coordinator.commands))
        XCTAssertFalse(coordinator.floatingPickers.present(picker, in: window, intent: intent))
        XCTAssertTrue(FieldEditorFocus.control(in: window) === field)
    }

    @MainActor
    func testSignatureHelpTracksTheLiveCaretAndDismissesWhenScrolledAway() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).go")
        let panel = SignatureHelpPanel()
        defer {
            panel.dismiss()
            window.close()
            try? FileManager.default.removeItem(at: file)
            defaults.removePersistentDomain(forName: suite)
        }
        let source = (1...200).map { "    result\($0) := printLabel(value\($0))\n" }.joined()
        try source.write(to: file, atomically: true, encoding: .utf8)
        window.setContentSize(NSSize(width: 950, height: 620))
        coordinator.openFile(file)
        window.contentView?.layoutSubtreeIfNeeded()
        await nextFloatingLayoutTurn()
        let editor = coordinator.activeEditor
        let caret = (source as NSString).range(of: "value12)").location
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: caret, length: 0)))
        let data = Data(#"{"signatures":[{"label":"printLabel(value: string)","parameters":[{"label":"value: string"}]}]}"#.utf8)
        let help = try JSONDecoder().decode(LSPSignatureHelp.self, from: data)
        XCTAssertTrue(panel.show(help, in: window, tracking: editor, at: caret))
        XCTAssertFalse(panel.canBecomeKey)
        let original = panel.frame
        let clip = try XCTUnwrap(editor.viewportClipView)
        clip.scroll(to: clip.bounds.origin.offsetFloating(dy: 32))
        await nextFloatingLayoutTurn()
        XCTAssertTrue(panel.parent === window)
        XCTAssertNotEqual(panel.frame.origin, original.origin)
        let moved = panel.frame
        window.setFrameOrigin(window.frame.origin.offsetFloating(dy: -20))
        await nextFloatingLayoutTurn()
        XCTAssertNotEqual(panel.frame.origin, moved.origin)
        clip.scroll(to: clip.bounds.origin.offsetFloating(dy: 800))
        await nextFloatingLayoutTurn()
        XCTAssertNil(editor.caretScreenRect(at: caret))
        XCTAssertNil(panel.parent)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testLiveRecentTabSwitcherChangesGlassWithoutTakingKeyFocus() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        defer {
            window.close()
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.showWindow(nil)
        coordinator.newDocument()
        coordinator.newDocument()
        let keyWindow = NSApp.keyWindow
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        XCTAssertTrue(coordinator.handleRecentNavigation(event, in: window))
        let switcher = try XCTUnwrap(coordinator.recentTabSwitcher)
        for mode in GlassSurfaceMode.allCases {
            coordinator.settings.glassSurfaceMode = mode
            XCTAssertEqual(switcher.surfaceMode, mode)
            XCTAssertFalse(switcher.canBecomeKey)
            XCTAssertFalse(switcher.isKeyWindow)
            XCTAssertTrue(NSApp.keyWindow === keyWindow)
        }
    }

    @MainActor
    func testFloatingPanelClampingUsesTheAnchorScreenAndShrinksOversizedFrames() {
        let screen = NSRect(x: -1280, y: -400, width: 1280, height: 800)
        let primary = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let excludedDock = NSRect(x: -1280, y: -350, width: 1280, height: 710)
        let tiny = NSRect(x: -410, y: -270, width: 240, height: 120)
        let anchor = NSRect(x: -407, y: -265, width: 4, height: 15)
        XCTAssertEqual(FloatingPanelGeometry.screenIndex(for: anchor, screens: [primary, screen]), 1)
        let outside = NSRect(x: -1350, y: -410, width: 2, height: 4)
        XCTAssertEqual(FloatingPanelGeometry.screenIndex(for: outside, screens: [primary, screen]), 1)
        for size in [NSSize(width: 540, height: 340), NSSize(width: 420, height: 280),
                     NSSize(width: 580, height: 112), NSSize(width: 620, height: 420)] {
            for x in [excludedDock.minX - 50, excludedDock.maxX + 50] {
                for y in [excludedDock.minY - 50, excludedDock.maxY + 50] {
                    let preferred = NSRect(origin: NSPoint(x: x, y: y), size: size)
                    let frame = FloatingPanelGeometry.clamp(preferred, to: excludedDock)
                    XCTAssertTrue(excludedDock.contains(frame))
                    XCTAssertEqual(frame.size, size)
                    let resized = FloatingPanelGeometry.clamp(preferred, to: tiny)
                    XCTAssertTrue(tiny.contains(resized))
                    XCTAssertEqual(resized.size, NSSize(width: min(size.width, tiny.width), height: min(size.height, tiny.height)))
                }
            }
        }
    }

    @MainActor
    private func floatingSubviews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(floatingSubviews(in:))
    }

    @MainActor
    private func nextFloatingLayoutTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}

private extension NSPoint {
    func offsetFloating(dy: CGFloat) -> Self { NSPoint(x: x, y: y + dy) }
}
