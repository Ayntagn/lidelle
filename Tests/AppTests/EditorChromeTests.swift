@testable import LiteEditPluginAPI
import LiteEditPluginSourceControl
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditLSP
@testable import LiteEditApp
import XCTest

final class EditorChromeTests: XCTestCase {
    @MainActor
    func testBreadcrumbMenusNavigateWorkspaceFilesAndDeepestSymbol() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("cmd")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("node_modules"),
                                                withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("main.go")
        let sibling = directory.appendingPathComponent("worker.go")
        let content = "package main\nfunc main() {\n work()\n}\n"
        try content.write(to: file, atomically: true, encoding: .utf8)
        try "".write(to: sibling, atomically: true, encoding: .utf8)
        let workspace = WorkspaceService(events: EventBus())
        workspace.openFolder(root)
        let bar = BreadcrumbBarView(workspace: workspace)
        let document = Document(fileURL: file, content: content)
        let symbols = try JSONDecoder().decode([LSPDocumentSymbol].self, from: Data("""
        [{"name":"main","kind":12,"range":{"start":{"line":1,"character":0},"end":{"line":3,"character":1}},
          "selectionRange":{"start":{"line":1,"character":5},"end":{"line":1,"character":9}},
          "children":[{"name":"work","kind":12,"range":{"start":{"line":2,"character":1},"end":{"line":2,"character":7}},
          "selectionRange":{"start":{"line":2,"character":1},"end":{"line":2,"character":5}}}]}]
        """.utf8))
        bar.showDocument(document)
        XCTAssertEqual(bar.segmentTitles, [root.lastPathComponent, "cmd", "main.go"])
        bar.updateSymbols(symbols, for: document, offset: 28)
        XCTAssertEqual(bar.segmentTitles.last, "work")
        bar.updateCursor(offset: 18)
        XCTAssertEqual(bar.segmentTitles.last, "main")
        bar.updateCursor(offset: 36)
        XCTAssertEqual(bar.segmentTitles.last, "main.go")

        var opened: URL?
        bar.onOpenFile = { opened = $0 }
        let directoryMenu = try XCTUnwrap(bar.menu(forSegment: 1))
        XCTAssertEqual(directoryMenu.items.map(\.title), ["main.go", "worker.go"])
        directoryMenu.performActionForItem(at: 1)
        XCTAssertEqual(opened?.standardizedFileURL, sibling.standardizedFileURL)

        let rootMenu = try XCTUnwrap(bar.menu(forSegment: 0))
        let submenu = try XCTUnwrap(rootMenu.item(withTitle: "cmd")?.submenu)
        submenu.delegate?.menuNeedsUpdate?(submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["main.go", "worker.go"])

        let standalone = BreadcrumbBarView(workspace: WorkspaceService(events: EventBus()))
        standalone.showDocument(document)
        XCTAssertEqual(standalone.segmentTitles, ["cmd", "main.go"])
        XCTAssertEqual(standalone.menu(forSegment: 1)?.items.map(\.title), ["main.go", "worker.go"])

        var jumped: LSPLocation?
        bar.onNavigate = { jumped = $0 }
        bar.updateCursor(offset: 28)
        let symbolsMenu = try XCTUnwrap(bar.menu(forSegment: 3))
        XCTAssertEqual(symbolsMenu.items.map(\.title), ["main", "work"])
        symbolsMenu.performActionForItem(at: 1)
        XCTAssertEqual(jumped?.range.start, LSPPosition(line: 2, character: 1))

        workspace.openFolder(directory)
        bar.showDocument(document)
        XCTAssertEqual(bar.segmentTitles, ["cmd", "main.go", "work"])
        workspace.openFolder(root)
        let moved = root.appendingPathComponent("renamed.go")
        var renamed = document
        try renamed.save(to: moved)
        bar.showDocument(renamed)
        XCTAssertEqual(bar.segmentTitles, [root.lastPathComponent, "renamed.go"])
        bar.showDiff("Working Tree")
        XCTAssertEqual(bar.segmentTitles, [L10n.text("Source Control"), "Working Tree"])
    }

    @MainActor
    func testTabSelectionAndModificationReuseViewsAndDispatchTheirActions() async throws {
        _ = NSApplication.shared
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
        let window = NSWindow(contentRect: bar.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }
        let first = TabItem(id: .document(DocumentID()), title: "main.go", isModified: false)
        let second = TabItem(id: .diff, title: "Changes", isModified: false)
        let delegate = TabActions()
        bar.delegate = delegate
        bar.setTabs([first, second], selectedID: first.id)
        let firstView = try XCTUnwrap(bar.tabView(for: first.id))
        let secondView = try XCTUnwrap(bar.tabView(for: second.id))
        XCTAssertTrue(firstView.isSelected)
        XCTAssertFalse(firstView.closeButton.isHidden)
        XCTAssertTrue(secondView.closeButton.isHidden)

        bar.updateTab(TabItem(id: second.id, title: second.title, isModified: true))
        XCTAssertFalse(secondView.modifiedIndicator.isHidden)
        secondView.selectButton.performClick(nil)
        XCTAssertEqual(delegate.selected, second.id)
        bar.selectTab(id: second.id)
        XCTAssertTrue(bar.tabView(for: first.id) === firstView)
        XCTAssertTrue(bar.tabView(for: second.id) === secondView)
        XCTAssertFalse(firstView.isSelected)
        XCTAssertTrue(secondView.isSelected)
        secondView.closeButton.performClick(nil)
        XCTAssertEqual(delegate.closed, second.id)

        bar.layoutSubtreeIfNeeded()
        func background(in appearance: NSAppearance.Name) throws -> NSColor {
            bar.appearance = NSAppearance(named: appearance)
            let bounds = secondView.bounds
            let bitmap = try XCTUnwrap(secondView.bitmapImageRepForCachingDisplay(in: bounds))
            secondView.cacheDisplay(in: bounds, to: bitmap)
            return try XCTUnwrap(bitmap.colorAt(x: 4, y: 4))
        }
        XCTAssertNotEqual(try background(in: .aqua), try background(in: .darkAqua))
        XCTAssertTrue(secondView.isSelected)
    }

    @MainActor
    func testStatusBarShowsBranchAndDiagnosticsAndRoutesButtons() async throws {
        _ = NSApplication.shared
        let bar = StatusBarView()
        var branchPickerClicks = 0
        var diagnosticsClicks = 0
        bar.onSwitchGitBranch = { branchPickerClicks += 1 }
        bar.onShowDiagnostics = { diagnosticsClicks += 1 }
        XCTAssertTrue(bar.branchButton.isHidden)
        bar.updateBranch("feature/native")
        bar.updateLanguageServer("gopls", errors: 2, warnings: 3)
        XCTAssertEqual(bar.branchButton.title, "feature/native")
        XCTAssertFalse(bar.branchButton.isHidden)
        let diagnostics = bar.diagnosticsButton.accessibilityLabel()
        XCTAssertTrue(diagnostics?.contains(L10n.errorCount(2)) == true)
        XCTAssertTrue(diagnostics?.contains(L10n.warningCount(3)) == true)
        bar.branchButton.performClick(nil)
        bar.diagnosticsButton.performClick(nil)
        XCTAssertEqual(branchPickerClicks, 1)
        XCTAssertEqual(diagnosticsClicks, 1)
        bar.updateBranch(nil)
        bar.updateLanguageServer(nil, errors: 0, warnings: 0)
        XCTAssertTrue(bar.branchButton.isHidden)
        XCTAssertTrue(bar.diagnosticsButton.isHidden)
    }

    @MainActor
    func testStandaloneRepositoryUpdatesTheStatusBranchThroughSourceControl() async throws {
        _ = NSApplication.shared
        let previousAppearance = NSApp.appearance
        defer { NSApp.appearance = previousAppearance }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try git(["init", "--quiet", "--template=", "-b", "native-ui"], in: directory)
        let file = directory.appendingPathComponent("notes.txt")
        try "Test workspace".write(to: file, atomically: true, encoding: .utf8)

        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        defer {
            coordinator.deactivateSidebarModules()
            window.close()
        }
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        let workspace = try XCTUnwrap(split.splitViewItems[1].viewController as? WorkspaceViewController)
        let branch = workspace.statusBar.branchButton

        coordinator.openFile(file)
        try await waitForBranch("native-ui", on: branch)
        coordinator.toggleSidebar()
        branch.performClick(nil)
        for _ in 0..<100 where coordinator.gitBranchPicker?.isVisible != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(coordinator.gitBranchPicker?.isVisible == true)
        XCTAssertFalse(coordinator.isSidebarVisible)
        coordinator.gitBranchPicker?.dismiss()
        try await coordinator.modules.activate(id: SourceControlModule.panel.id.rawValue)

        try git(["symbolic-ref", "HEAD", "refs/heads/updated-ui"], in: directory)
        coordinator.runGitCommand(.gitRefresh)
        try await waitForBranch("updated-ui", on: branch)

        coordinator.newDocument()
        XCTAssertTrue(branch.isHidden)
    }

    @MainActor
    func testQuickOpenUsesSystemMaterialAndLaysOutItsSearchAndResults() async throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: .titled, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let panel = QuickOpenPanel(relativeTo: parent, source: .symbols { _ in [] })
        defer {
            panel.close()
            parent.close()
        }
        let surface = try XCTUnwrap(panel.contentView as? GlassSurfaceView)
        let content = surface.contentView
        if !surface.isOpaqueSurface {
            if #available(macOS 26.0, *) {
                let glass = try XCTUnwrap(surface.subviews.first as? NSGlassEffectView)
                XCTAssertEqual(glass.style, .regular)
                XCTAssertEqual(glass.cornerRadius, 14)
                XCTAssertTrue(glass.contentView === content)
            } else {
                let effect = try XCTUnwrap(surface.subviews.first as? NSVisualEffectView)
                XCTAssertEqual(effect.material, .popover)
                XCTAssertEqual(effect.blendingMode, .behindWindow)
                XCTAssertTrue(effect.subviews.contains(content))
            }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            parent.appearance = NSAppearance(named: appearance)
            surface.layoutSubtreeIfNeeded()
            XCTAssertEqual(content.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
            let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
            XCTAssertEqual((scroll.documentView as? NSTableView)?.style, .inset)
            XCTAssertGreaterThan(scroll.frame.width, 450)
            XCTAssertGreaterThan(scroll.frame.height, 200)
            XCTAssertTrue(content.bounds.contains(scroll.frame))
        }
    }

    @MainActor
    func testDiffTintsAdaptAndKeepCodeAtAccessibleContrast() async throws {
        for color in [DiffViewerViewController.additionLineColor, DiffViewerViewController.deletionLineColor,
                      DiffViewerViewController.additionWordColor, DiffViewerViewController.deletionWordColor] {
            let samples = try [NSAppearance.Name.aqua, .darkAqua].map { name in
                let appearance = try XCTUnwrap(NSAppearance(named: name))
                var sample: NSColor?
                appearance.performAsCurrentDrawingAppearance {
                    guard let tint = color.usingColorSpace(.sRGB),
                          let text = Theme.foreground.usingColorSpace(.sRGB) else { return }
                    func luminance(_ color: NSColor) -> CGFloat {
                        func linear(_ component: CGFloat) -> CGFloat {
                            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
                        }
                        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                            + 0.0722 * linear(color.blueComponent)
                    }
                    let a = luminance(tint), b = luminance(text)
                    XCTAssertEqual(tint.alphaComponent, 1)
                    XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5)
                    sample = tint
                }
                return try XCTUnwrap(sample)
            }
            XCTAssertNotEqual(samples[0], samples[1])
        }
    }

    @MainActor
    private func waitForBranch(_ name: String, on button: NSButton) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while button.title != name, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(button.title, name)
        XCTAssertFalse(button.isHidden)
    }

    private func git(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

}

@MainActor
private final class TabActions: TabBarViewDelegate {
    var selected: TabID?
    var closed: TabID?

    func tabBarDidSelectTab(id: TabID) { selected = id }
    func tabBarDidCloseTab(id: TabID) { closed = id }
}
