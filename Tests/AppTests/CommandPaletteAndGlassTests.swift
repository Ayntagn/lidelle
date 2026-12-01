@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor
import XCTest
@testable import LiteEditApp

final class CommandPaletteAndGlassTests: XCTestCase {
    @MainActor
    func testFindHUDMovesWithFocusAndKeepsItsQuery() async throws {
        _ = NSApplication.shared
        let name = "FindHUD.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let window = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { window.window?.close(); defaults.removePersistentDomain(forName: name) }
        let split = try XCTUnwrap(window.window?.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        window.window?.setContentSize(NSSize(width: 1100, height: 720))
        split.view.layoutSubtreeIfNeeded()
        let first = workspace.focusedPane
        window.showFind()
        let find = try XCTUnwrap(workspace.findBar)
        find.searchField.stringValue = "needle"
        XCTAssertTrue(workspace.findSurface?.isDescendant(of: first.view) == true)
        XCTAssertTrue(window.splitPane(.sideBySide))
        let second = workspace.focusedPane
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertTrue(workspace.findSurface?.isDescendant(of: second.view) == true)
        XCTAssertEqual(find.searchField.stringValue, "needle")
        window.focusPane(first.id)
        XCTAssertTrue(workspace.findSurface?.isDescendant(of: first.view) == true)
        _ = find.control(find.searchField, textView: NSTextView(),
                                      doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(workspace.findSurface)
        XCTAssertTrue((window.window?.firstResponder as? NSView)?.isDescendant(of: first.view) == true)
    }

    @MainActor
    func testFindActionsOperateOnTheFocusedPane() async throws {
        _ = NSApplication.shared
        let name = "FindActions.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            coordinator.window?.close()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let left = folder.appendingPathComponent("left.txt")
        let right = folder.appendingPathComponent("right.txt")
        try "left needle".write(to: left, atomically: true, encoding: .utf8)
        try "right needle and needle again".write(to: right, atomically: true, encoding: .utf8)
        coordinator.window?.setContentSize(NSSize(width: 1100, height: 720))
        coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        coordinator.openFile(left)
        let leftPane = coordinator.editorLayout.focusedPaneID
        let leftEditor = try XCTUnwrap(descendants(of: coordinator.activeEditor.view).compactMap { $0 as? NSTextView }.first)
        coordinator.showFind()
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        coordinator.openFile(right)
        let rightEditor = coordinator.activeEditor
        let rightText = try XCTUnwrap(descendants(of: rightEditor.view).compactMap { $0 as? NSTextView }.first)
        rightText.setSelectedRange(NSRange(location: 0, length: 0))
        coordinator.findBarNext("needle", caseSensitive: true, regex: false)
        XCTAssertEqual(rightEditor.selectedUTF16Range, NSRange(location: 6, length: 6))
        coordinator.findBarPrev("needle", caseSensitive: true, regex: false)
        XCTAssertEqual(rightEditor.selectedUTF16Range, NSRange(location: 17, length: 6))
        coordinator.findBarReplace("needle", with: "match", caseSensitive: true)
        XCTAssertEqual(rightText.string, "right needle and match again")
        coordinator.focusPane(leftPane)
        coordinator.findBarReplaceAll("needle", with: "match", caseSensitive: true)
        XCTAssertEqual(leftEditor.string, "left match")
        XCTAssertEqual(rightText.string, "right needle and match again")
    }

    @MainActor
    func testReduceTransparencyChangesGlassHostAndRetainsContent() async {
        _ = NSApplication.shared
        var reduceTransparency = false
        let surface = GlassSurfaceView(reduceTransparency: { reduceTransparency })
        let content = surface.contentView
        XCTAssertFalse(surface.isOpaqueSurface)
        if #available(macOS 26.0, *) { XCTAssertTrue(surface.subviews.first is NSGlassEffectView) }
        surface.surfaceMode = .opaqueEditor
        XCTAssertTrue(surface.isOpaqueSurface)
        surface.surfaceMode = .translucentGlass
        XCTAssertFalse(surface.isOpaqueSurface)
        reduceTransparency = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                   object: nil)
        XCTAssertTrue(surface.isOpaqueSurface)
        XCTAssertTrue(content === surface.contentView)
        XCTAssertTrue(content.isDescendant(of: surface))
    }

    @MainActor
    func testOnlyTranslucentModeMountsOneStationaryEditorBackdropAcrossSplits() async throws {
        _ = NSApplication.shared
        let name = "EditorBackdrop.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { coordinator.window?.close(); defaults.removePersistentDomain(forName: name) }
        let window = try XCTUnwrap(coordinator.window)
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        window.setContentSize(NSSize(width: 1100, height: 720))
        split.view.layoutSubtreeIfNeeded()
        XCTAssertNil(workspace.editorBackdrop)
        XCTAssertNil(workspace.editorScrim)
        coordinator.settings.glassSurfaceMode = .opaqueEditor
        XCTAssertNil(workspace.findSurface)
        coordinator.showFind()
        XCTAssertTrue(workspace.findSurface?.isOpaqueSurface == true)
        coordinator.findBarDismissed()
        XCTAssertNil(workspace.editorBackdrop)
        XCTAssertNil(workspace.editorScrim)
        coordinator.settings.glassSurfaceMode = .translucentGlass
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            XCTAssertNil(workspace.editorBackdrop)
            XCTAssertNil(workspace.editorScrim)
            return
        }
        let backdrop = try XCTUnwrap(workspace.editorBackdrop)
        let scrim = try XCTUnwrap(workspace.editorScrim)
        let parent = try XCTUnwrap(backdrop.superview)
        XCTAssertEqual(backdrop.material, .underWindowBackground)
        XCTAssertEqual(backdrop.blendingMode, .behindWindow)
        XCTAssertFalse(backdrop.isHidden)
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        XCTAssertTrue(workspace.editorBackdrop === backdrop)
        XCTAssertTrue(backdrop.superview === parent)
        XCTAssertTrue(workspace.editorScrim === scrim)
        for pane in workspace.splitContainer.panes.values {
            XCTAssertFalse(backdrop.isDescendant(of: pane.view))
        }
        coordinator.settings.glassSurfaceMode = .chromeGlass
        XCTAssertNil(workspace.editorBackdrop)
        XCTAssertNil(workspace.editorScrim)
        XCTAssertNil(backdrop.superview)
        XCTAssertNil(scrim.superview)
        coordinator.settings.glassSurfaceMode = .translucentGlass
        XCTAssertTrue(try XCTUnwrap(workspace.editorBackdrop).superview === parent)
        XCTAssertTrue(try XCTUnwrap(workspace.editorScrim).superview === parent)
    }

    @MainActor
    func testSettingsControlsChangeSurfaceModeOpacityAndLightTheme() async throws {
        _ = NSApplication.shared
        let name = "AppearanceSettings.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = ModuleSettingsStore(defaults: defaults)
        let catalog = ThemeCatalog()
        let manager = ThemeManager(settings: settings, catalog: catalog, reduceTransparency: { false },
                                   increaseContrast: { true })
        let controller = SettingsWindowController(settings: settings, themeManager: manager, themeCatalog: catalog)
        let content = try XCTUnwrap(controller.window?.contentView)
        let controls = descendants(of: content).compactMap { $0 as? NSControl }
        let surface = try XCTUnwrap(controls.first { $0.accessibilityLabel() == L10n.text("Surface Mode") } as? NSPopUpButton)
        let slider = try XCTUnwrap(controls.first { $0.accessibilityLabel() == L10n.text("Editor Backdrop Opacity") } as? NSSlider)
        let light = try XCTUnwrap(controls.first { $0.accessibilityLabel() == L10n.text("Light Theme") } as? NSPopUpButton)
        let dark = try XCTUnwrap(controls.first { $0.accessibilityLabel() == L10n.text("Dark Theme") } as? NSPopUpButton)
        XCTAssertEqual(surface.titleOfSelectedItem, L10n.text("Chrome Glass"))
        XCTAssertFalse(slider.isEnabled)
        XCTAssertEqual(light.numberOfItems + dark.numberOfItems, 12)
        surface.selectItem(withTitle: L10n.text("Translucent Glass"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(surface.action), to: surface.target, from: surface))
        XCTAssertTrue(slider.isEnabled)
        slider.doubleValue = 0.60
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(slider.action), to: slider.target, from: slider))
        XCTAssertEqual(settings.editorBackdropOpacity, 0.60)
        XCTAssertNotEqual(slider.accessibilityValue() as? String, "60%")
        light.selectItem(withTitle: "Solarized Light")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(light.action), to: light.target, from: light))
        XCTAssertEqual(settings.lightThemeID, "solarized-light")
        XCTAssertTrue(controls.compactMap { $0 as? NSButton }.contains { $0.title == L10n.text("Import Theme…") })
        XCTAssertTrue(controls.compactMap { $0 as? NSButton }.contains { $0.title == L10n.text("Reload Themes") })
    }

    @MainActor
    func testSettingsImportMakesCustomThemeSelectableAndReportsInvalidJSON() async throws {
        _ = NSApplication.shared
        let name = "ImportTheme.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let settings = ModuleSettingsStore(defaults: defaults)
        let catalog = ThemeCatalog(directoryURL: folder.appendingPathComponent("themes", isDirectory: true))
        let manager = ThemeManager(settings: settings, catalog: catalog)
        let controller = SettingsWindowController(settings: settings, themeManager: manager, themeCatalog: catalog)
        let views = descendants(of: try XCTUnwrap(controller.window?.contentView))
        let dark = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }
            .first { $0.accessibilityLabel() == L10n.text("Dark Theme") })
        let source = folder.appendingPathComponent("evening.json")
        try Data(#"{"version":1,"id":"evening","name":"Evening","appearance":"dark","base":"tokyo-night","colors":{}}"#.utf8)
            .write(to: source)
        controller.importTheme(from: source)
        let importDeadline = ContinuousClock.now + .seconds(2)
        while dark.item(withTitle: "Evening") == nil, ContinuousClock.now < importDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(dark.item(withTitle: "Evening"))
        dark.selectItem(withTitle: "Evening")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(dark.action), to: dark.target, from: dark))
        XCTAssertEqual(settings.darkThemeID, "evening")

        let invalid = folder.appendingPathComponent("invalid.json")
        try Data("{".utf8).write(to: invalid)
        controller.importTheme(from: invalid)
        func hasError() -> Bool {
            views.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("invalid.json:") }
        }
        let errorDeadline = ContinuousClock.now + .seconds(2)
        while !hasError(), ContinuousClock.now < errorDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(hasError())
        XCTAssertEqual(settings.darkThemeID, "evening")
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }
}
