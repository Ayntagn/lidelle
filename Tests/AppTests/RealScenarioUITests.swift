import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
import LiteEditPluginExplorer
import LiteEditWorkspaceUI
@testable import LiteEditApp
import QuartzCore
import XCTest

final class RealScenarioUITests: XCTestCase {
    @MainActor
    func testWorkspaceLayoutAcrossWindowSizesAndLanguages() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent("Sources/语言服务/Long Workspace Feature/Implementation", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Workspace Presentation and Navigation – 代码编辑显示回归 🧪.txt"
        let file = directory.appendingPathComponent(name)
        try "first line\nsecond line\n".write(to: file, atomically: true, encoding: .utf8)

        for mode in [AppLanguageMode.english, .simplifiedChinese] {
            try L10n.withCatalog(.init(mode: mode)) {
                let suite = UUID().uuidString
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults,
                                                    pluginDescriptors: { _ in [] })
                let window = try XCTUnwrap(coordinator.window)
                window.setFrameAutosaveName("")
                defer { window.close() }
                let content = try XCTUnwrap(window.contentView)
                coordinator.workspace.openFolder(root)
                coordinator.openFile(file)
                XCTAssertEqual(window.title, "Lidelle — \(name)")
                resize(window, width: 1600, height: 1000)
                coordinator.setInspectorVisible(true)
                coordinator.showDiagnostics()
                coordinator.workspaceVC.setFindBarVisible(true)
                let pane = coordinator.workspaceVC.focusedPane
                pane.showDiskState(.changed)
                let status = coordinator.workspaceVC.statusBar
                status.updateBranch("feature/workspace-layout-with-long-path-and-labels-中文分支")
                status.updateCursor(line: 1_000_000, col: 10_000)
                status.updateLanguageServer("Long running language server · 语言服务索引正在更新", errors: 123, warnings: 456)
                let banner = try XCTUnwrap(pane.view.subviews.compactMap { $0 as? DiskChangeBanner }.first)
                XCTAssertEqual(L10n.locale.identifier, mode == .english ? "en" : "zh-Hans")

                for (width, height) in [(640, 420), (800, 500), (1100, 720), (1600, 1000)] {
                    resize(window, width: width, height: height)
                    XCTAssertEqual(window.frame.width, CGFloat(width), accuracy: 1)
                    XCTAssertEqual(window.frame.height, CGFloat(height), accuracy: 1)
                    let context = "\(L10n.locale.identifier) \(width)×\(height)"
                    assertOwnedLayout(in: content, context: context)
                    let find = try XCTUnwrap(coordinator.workspaceVC.findSurface)
                    XCTAssertFalse(find.isHidden, context)
                    let findFrame = pane.view.convert(find.bounds, from: find)
                    XCTAssertTrue(pane.view.bounds.contains(findFrame), context)
                    XCTAssertFalse(findFrame.intersects(banner.frame), context)
                    let controls = banner.subviews.flatMap(\.subviews)
                    let compare = L10n.text("Compare with Disk")
                    let menuAction = controls.compactMap { $0 as? NSPopUpButton }.contains { $0.item(withTitle: compare) != nil }
                    let directAction = controls.flatMap(\.subviews).compactMap { $0 as? NSButton }.contains { $0.title == compare }
                    XCTAssertTrue(menuAction || directAction, context)
                    let diagnostics = status.convert(status.diagnosticsButton.bounds, from: status.diagnosticsButton)
                    let drawer = status.convert(status.drawerButton.bounds, from: status.drawerButton)
                    XCTAssertGreaterThan(diagnostics.width, 16, context)
                    XCTAssertFalse(diagnostics.intersects(drawer), context)
                }
            }
        }
    }

    @MainActor
    func testSettingsAndWelcomeScrollInCompactWindows() throws {
        _ = NSApplication.shared
        for mode in [AppLanguageMode.english, .simplifiedChinese] {
            try L10n.withCatalog(.init(mode: mode)) {
                let suite = UUID().uuidString
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let settings = ModuleSettingsStore(defaults: defaults)
                let themes = ThemeCatalog()
                let manager = ThemeManager(settings: settings, catalog: themes)
                let controller = SettingsWindowController(settings: settings, themeManager: manager, themeCatalog: themes)
                let settingsWindow = try XCTUnwrap(controller.window)
                defer { settingsWindow.close() }
                XCTAssertEqual(settingsWindow.title, mode == .english ? "Lidelle Settings" : "Lidelle 设置")
                XCTAssertTrue(settingsWindow.styleMask.contains(.resizable))
                settingsWindow.setContentSize(NSSize(width: 380, height: 320))
                let settingsView = try XCTUnwrap(settingsWindow.contentView)
                let settingsScroll = try XCTUnwrap(settingsView.subviews.compactMap { $0 as? NSScrollView }.first)
                settingsView.layoutSubtreeIfNeeded()
                settingsView.layoutSubtreeIfNeeded()
                try assertScrollEndIsReachable(settingsScroll)

                let window = makeWindow(width: 200, height: 120)
                defer { window.close() }
                let welcome = WelcomeView()
                let host = try XCTUnwrap(window.contentView)
                welcome.translatesAutoresizingMaskIntoConstraints = false
                host.addSubview(welcome)
                NSLayoutConstraint.activate([
                    welcome.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    welcome.topAnchor.constraint(equalTo: host.topAnchor),
                    welcome.widthAnchor.constraint(equalToConstant: 200),
                    welcome.heightAnchor.constraint(equalToConstant: 120),
                ])
                welcome.update(projects: (1...10).map { URL(fileURLWithPath: "/Workspace/编辑器/Recent Project \($0)") },
                               canReturn: true)
                host.layoutSubtreeIfNeeded()
                host.layoutSubtreeIfNeeded()
                let actions = try XCTUnwrap(welcome.openFolderButton.superview as? NSStackView)
                XCTAssertEqual(welcome.frame.width, 200, accuracy: 1)
                XCTAssertEqual(actions.orientation, .vertical,
                               "Window \(window.frame), welcome \(welcome.frame), clip \(welcome.contentView.bounds), actions \(actions.frame)")
                XCTAssertLessThanOrEqual(actions.frame.width, welcome.contentView.bounds.width)
                try assertScrollEndIsReachable(welcome)
            }
        }
    }

    @MainActor
    func testResizingAnOverflowingTabStripPreservesManualScroll() throws {
        _ = NSApplication.shared
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 300, height: 29))
        let window = makeWindow(width: 300, height: 29)
        defer { window.close() }
        window.contentView = bar
        let tabs = (1...18).map { TabItem(id: .document(DocumentID()), title: "file-\($0).go", isModified: false) }
        let first = try XCTUnwrap(tabs.first)
        let last = try XCTUnwrap(tabs.last)
        bar.setTabs(tabs, selectedID: first.id)
        bar.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSScrollView }.first)
        scroll.contentView.scroll(to: NSPoint(x: 700, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let manualOrigin = scroll.contentView.bounds.minX
        XCTAssertGreaterThan(manualOrigin, 0)

        window.setContentSize(NSSize(width: 340, height: 29))
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minX, manualOrigin, accuracy: 1)
        bar.selectTab(id: last.id)
        bar.layoutSubtreeIfNeeded()
        let selected = try XCTUnwrap(bar.tabFrame(for: last.id))
        XCTAssertTrue(scroll.documentVisibleRect.contains(selected))
    }

    @MainActor
    func testTitlebarHasReadableBackingAcrossGlassModesAndAppearances() throws {
        _ = NSApplication.shared
        let originalAppearance = NSApp.appearance
        let suite = "Titlebar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        defer {
            window.close()
            NSApp.appearance = originalAppearance
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.toolbarController.updateTitle("basic", branch: "main")
        let toolbar = try XCTUnwrap(window.toolbar)
        let title = try XCTUnwrap(toolbar.items.compactMap { $0.view as? NSStackView }.first)
        let labels = title.arrangedSubviews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.map(\.stringValue), ["basic", "main"])

        let root = coordinator.workspaceVC.view
        let content = try XCTUnwrap(window.contentView)
        for appearance in [AppAppearanceMode.light, .dark] {
            coordinator.settings.appearanceMode = appearance
            for mode in GlassSurfaceMode.allCases {
                coordinator.settings.glassSurfaceMode = mode
                resize(window, width: 1100, height: 720)
                let top = root.safeAreaRect.maxY
                let context = "\(appearance), \(mode)"
                XCTAssertGreaterThan(root.bounds.maxY - top, 0, context)
                XCTAssertEqual(content.convert(root.bounds, from: root).maxY, content.bounds.maxY,
                               accuracy: 1, context)
                XCTAssertTrue(window.titlebarAppearsTransparent, context)

                let backgrounds: [LiteEditCore.RGBColor]
                if mode == .translucentGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                    let backdrop = try XCTUnwrap(coordinator.workspaceVC.editorBackdrop)
                    let scrim = try XCTUnwrap(coordinator.workspaceVC.editorScrim)
                    for surface in [backdrop, scrim] {
                        XCTAssertTrue(surface.superview === root, context)
                        XCTAssertEqual(root.convert(surface.bounds, from: surface), root.bounds, context)
                    }
                    XCTAssertEqual(backdrop.material, .underWindowBackground, context)
                    XCTAssertEqual(backdrop.blendingMode, .behindWindow, context)
                    XCTAssertFalse(window.isOpaque, context)
                    let tint = try rgb(scrim.fillColor)
                    XCTAssertGreaterThan(tint.alpha, 0, context)
                    backgrounds = [0.0, 1.0].map { level in
                        tint.composited(over: LiteEditCore.RGBColor(red: level, green: level, blue: level))
                    }
                } else {
                    let sample = try XCTUnwrap(pixel(in: bitmap(of: root), x: root.bounds.midX,
                                                     y: (top + root.bounds.maxY) / 2))
                    XCTAssertGreaterThan(sample.alphaComponent, 0.7, context)
                    XCTAssertTrue(window.isOpaque, context)
                    XCTAssertEqual(window.backgroundColor, coordinator.themeManager.palette(for: window.effectiveAppearance).background,
                                   context)
                    backgrounds = [try rgb(sample)]
                }
                for label in labels {
                    let ink = try rgb(XCTUnwrap(label.textColor))
                    for background in backgrounds {
                        XCTAssertGreaterThanOrEqual(ink.composited(over: background).contrastRatio(with: background),
                                                    4.5, "\(label.stringValue) in \(context)")
                    }
                }
            }
        }
    }

    @MainActor
    func testStickyScopeCoversUnderlyingScrolledTextPixels() async throws {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = documents.newDocument()
        documents.setLanguage(.go, for: document.id)
        let body = (1...60).map { "    println(\"Scrolled source text, row \($0), must stay below the header\")\n" }.joined()
        documents.updateContent(id: document.id, content: "package p\nfunc sticky() {\n" + body + "}\n")
        let editor = EditorViewController(documents: documents, events: events)
        let window = makeWindow(width: 530, height: 180)
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        host.wantsLayer = true
        editor.view.frame = host.bounds
        host.addSubview(editor.view)
        editor.scrollView.wantsLayer = true
        host.layoutSubtreeIfNeeded()
        for _ in 0..<200 where editor.paneFolds.regions.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        editor.scrubOverview(to: 0.5)
        editor.syntaxViewportChanged()
        host.layoutSubtreeIfNeeded()

        let overlay = try XCTUnwrap(editor.stickyOverlay)
        let layout = try XCTUnwrap(editor.textView.layoutManager)
        XCTAssertEqual(overlay.headers.map(\.text), ["func sticky() {"])
        XCTAssertEqual(overlay.bounds.height, ceil(layout.defaultLineHeight(for: Theme.editorFont)))
        XCTAssertTrue(overlay.wantsLayer)
        XCTAssertTrue(overlay.isOpaque)
        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.minY, 0)
        let band = host.convert(overlay.bounds, from: overlay).insetBy(dx: 2, dy: 1)
        let covered = try backingBitmap(of: host)
        overlay.isHidden = true
        let exposed = try backingBitmap(of: host)
        overlay.isHidden = false
        editor.scrollView.isHidden = true
        let withoutSource = try backingBitmap(of: host)

        let sourceBand = band.intersection(NSRect(x: 210, y: band.minY, width: 220, height: band.height))
        XCTAssertGreaterThan(changedPixels(covered, exposed, in: sourceBand), 20,
                             "The scroll view has visible glyphs in the header band when uncovered.")
        XCTAssertEqual(changedPixels(covered, withoutSource, in: band), 0,
                       "Showing the scrolled source must leave the entire sticky header unchanged.")
    }

    @MainActor
    func testExplorerSelectionClipsAtTheHeaderAndFooterAfterScrolling() throws {
        _ = NSApplication.shared
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = base.appendingPathComponent("Explorer-回归", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for index in 1...60 {
            try Data().write(to: folder.appendingPathComponent("source-\(index).go"))
        }
        let workspace = WorkspaceService(events: EventBus())
        workspace.openFolder(folder)
        let explorer = SidebarViewController(workspace: workspace)
        let window = makeWindow(width: 240, height: 260)
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let background = AppearanceBackgroundView(fillColor: .white)
        window.contentView = background
        let sidebar = explorer.view
        sidebar.frame = background.bounds
        sidebar.autoresizingMask = [.width, .height]
        background.addSubview(sidebar)
        explorer.openFolder(folder)
        background.layoutSubtreeIfNeeded()

        let outline = try XCTUnwrap(explorer.outlineView)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        let header = try XCTUnwrap(sidebar.subviews.compactMap { $0 as? NSTextField }.first)
        let footer = try XCTUnwrap(sidebar.subviews.compactMap { $0 as? NSBox }.first)
        let clip = scroll.contentView
        let row = 24
        XCTAssertEqual(outline.numberOfRows, 60)
        let rowRect = outline.rect(ofRow: row)
        for offset in [rowRect.midY, rowRect.midY - clip.bounds.height] {
            outline.deselectAll(nil)
            clip.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(clip)
            XCTAssertGreaterThan(clip.bounds.minY, 0)
            let before = try bitmap(of: background)
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            let after = try bitmap(of: background)

            let viewport = background.convert(clip.bounds, from: clip)
            let visibleRow = background.convert(rowRect, from: outline).intersection(viewport)
            XCTAssertGreaterThan(visibleRow.height, 3, "The selected row must cross a clip edge.")
            XCTAssertLessThan(visibleRow.height, rowRect.height)
            let stripe = NSRect(x: visibleRow.midX, y: visibleRow.minY + 2, width: 25, height: visibleRow.height - 4)
            XCTAssertGreaterThan(changedPixels(before, after, in: stripe), 0, "The bitmap must contain the row highlight.")
            let headerBand = NSRect(x: 0, y: viewport.maxY, width: background.bounds.width,
                                    height: background.convert(header.bounds, from: header).maxY - viewport.maxY)
            // NSBox includes padding on both sides of its hairline. Sample only the
            // portion belonging to the footer, outside the content clip.
            let footerBand = NSRect(x: 16, y: 0, width: background.bounds.width - 32, height: viewport.minY)
            let footerFrame = background.convert(footer.bounds, from: footer).intersection(footerBand)
            let highlight = try XCTUnwrap(pixel(in: after, x: stripe.midX, y: stripe.midY))
            XCTAssertNotEqual(highlight, pixel(in: before, x: stripe.midX, y: stripe.midY))
            XCTAssertGreaterThan(headerBand.height, 0)
            XCTAssertGreaterThan(footerFrame.height, 0)
            XCTAssertEqual(changedPixels(before, after, in: headerBand, matching: highlight), 0)
            XCTAssertEqual(changedPixels(before, after, in: footerFrame, matching: highlight), 0,
                           "Footer \(footerFrame) viewport \(viewport) row \(visibleRow) bitmap \(before.size)")
        }
    }

    @MainActor
    func testExplorerClearsPreviouslySelectedRowsFromItsBackingLayers() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.go", "b.go", "c.go"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }

        let workspace = WorkspaceService(events: EventBus())
        workspace.openFolder(folder)
        let explorer = SidebarViewController(workspace: workspace)
        let window = makeWindow(width: 240, height: 160)
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let background = AppearanceBackgroundView(fillColor: .white)
        background.wantsLayer = true
        window.contentView = background
        explorer.view.frame = background.bounds
        explorer.view.autoresizingMask = [.width, .height]
        background.addSubview(explorer.view)
        explorer.openFolder(folder)
        background.layoutSubtreeIfNeeded()

        let outline = try XCTUnwrap(explorer.outlineView)
        XCTAssertEqual(outline.numberOfRows, 3)
        let stripes = (0..<3).map { row -> NSRect in
            let bounds = background.convert(outline.rect(ofRow: row), from: outline)
            return NSRect(x: bounds.midX, y: bounds.minY + 4, width: 50, height: bounds.height - 8)
        }
        let unselected = try backingBitmap(of: background)
        for row in 0..<3 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            let rendered = try backingBitmap(of: background)
            XCTAssertGreaterThan(changedPixels(unselected, rendered, in: stripes[row]), 0,
                                 "The selected row must contain the accent fill.")
            if row == 2 {
                XCTAssertEqual(outline.selectedRowIndexes, IndexSet(integer: 2))
                for previous in 0..<row {
                    XCTAssertEqual(changedPixels(unselected, rendered, in: stripes[previous]), 0,
                                   "Row \(previous) must have no highlight pixels after deselection.")
                }
            }
        }
        let row = try XCTUnwrap(outline.rowView(atRow: 2, makeIfNecessary: false))
        let rowLayer = try XCTUnwrap(row.layer)
        XCTAssertEqual(row.selectionHighlightStyle, .none)
        XCTAssertTrue(row.isSelected)
        XCTAssertFalse(rowLayer.needsDisplay())
        row.isSelected = false
        XCTAssertTrue(rowLayer.needsDisplay(), "Clearing selection must invalidate the row backing.")
        rowLayer.displayIfNeeded()
        XCTAssertFalse(rowLayer.needsDisplay())
        row.isEmphasized.toggle()
        XCTAssertTrue(rowLayer.needsDisplay(), "An emphasis change must invalidate the row backing.")
        row.isSelected = true
        row.isEmphasized = true
        rowLayer.displayIfNeeded()
        XCTAssertFalse(rowLayer.needsDisplay())
        row.prepareForReuse()
        XCTAssertFalse(row.isSelected)
        XCTAssertFalse(row.isEmphasized)
        XCTAssertTrue(rowLayer.needsDisplay())
    }

    @MainActor
    func testWorkspaceSymbolImagesReuseTheirConfiguration() throws {
        let badge = WorkspaceIconBadge(symbol: "folder.fill", color: .systemBlue)
        let image = try XCTUnwrap(badge.image(size: 13, colored: true))
        let second = try XCTUnwrap(badge.image(size: 13, colored: true))
        let otherColor = WorkspaceIconBadge(symbol: badge.symbol, color: .systemPurple)
        XCTAssertTrue(image === second)
        XCTAssertFalse(image === otherColor.image(size: 13, colored: true))
        XCTAssertFalse(image === badge.image(size: 14, colored: true))
        XCTAssertFalse(image === badge.image(size: 13))
        WorkspaceIconBadge.clearCache()
        XCTAssertFalse(image === badge.image(size: 13, colored: true))
    }

    @MainActor
    func testWorkspaceSymbolCacheKeepsOnlyRecentConfigurations() throws {
        WorkspaceIconBadge.clearCache()
        defer { WorkspaceIconBadge.clearCache() }
        let badge = WorkspaceIconBadge.document
        let oldest = try XCTUnwrap(badge.image(size: 8))
        let recent = try XCTUnwrap(badge.image(size: 9))
        for index in 0..<127 {
            let color = NSColor(srgbRed: CGFloat(index) / 127, green: 0, blue: 1, alpha: 1)
            _ = WorkspaceIconBadge(symbol: badge.symbol, color: color).image(size: 10, colored: true)
            XCTAssertTrue(recent === badge.image(size: 9))
        }
        XCTAssertFalse(oldest === badge.image(size: 8))
    }

    @MainActor
    private func assertScrollEndIsReachable(_ scroll: NSScrollView) throws {
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        XCTAssertTrue(scroll.clipsToBounds)
        XCTAssertTrue(clip.clipsToBounds)
        XCTAssertFalse(scroll.automaticallyAdjustsContentInsets)
        XCTAssertGreaterThan(document.frame.height, clip.bounds.height)
        var end = clip.bounds
        end.origin.y = document.frame.maxY
        clip.scroll(to: clip.constrainBoundsRect(end).origin)
        scroll.reflectScrolledClipView(clip)
        XCTAssertGreaterThan(clip.bounds.minY, 0)
        XCTAssertEqual(clip.bounds.maxY, document.frame.maxY, accuracy: 1)
    }

    @MainActor
    private func resize(_ window: NSWindow, width: Int, height: Int) {
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: width, height: height)), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func assertOwnedLayout(in view: NSView, context: String) {
        guard !view.isHidden else { return }
        let frame = view.frame
        let name = "\(context) \(type(of: view)) \(frame)"
        XCTAssertTrue([frame.minX, frame.minY, frame.size.width, frame.size.height].allSatisfy(\.isFinite), name)
        XCTAssertGreaterThanOrEqual(frame.size.width, 0, name)
        XCTAssertGreaterThanOrEqual(frame.size.height, 0, name)
        if !view.translatesAutoresizingMaskIntoConstraints, view is NSStackView || view is NSControl || view is NSScrollView {
            if view.hasAmbiguousLayout {
                let owners = sequence(first: view, next: { $0.superview }).map { String(describing: type(of: $0)) }
                XCTFail("\(name) \(owners.joined(separator: " / "))")
            }
        }
        if let scroll = view as? NSScrollView {
            if let document = scroll.documentView, !document.translatesAutoresizingMaskIntoConstraints {
                assertOwnedLayout(in: document, context: context)
            }
        } else if !(view is NSControl) {
            for child in view.subviews { assertOwnedLayout(in: child, context: context) }
        }
    }

    @MainActor
    private func makeWindow(width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func bitmap(of view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    @MainActor
    private func backingBitmap(of view: NSView) throws -> NSBitmapImageRep {
        view.displayIfNeeded()
        CATransaction.flush()
        let layer = try XCTUnwrap(view.layer)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
                                                  pixelsHigh: Int(view.bounds.height), bitsPerSample: 8,
                                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        layer.render(in: context.cgContext)
        return bitmap
    }

    private func pixel(in bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> NSColor? {
        let scale = CGFloat(bitmap.pixelsWide) / bitmap.size.width
        return bitmap.colorAt(x: Int(x * scale), y: bitmap.pixelsHigh - 1 - Int(y * scale))
    }

    private func rgb(_ color: NSColor) throws -> LiteEditCore.RGBColor {
        let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
        return LiteEditCore.RGBColor(red: srgb.redComponent, green: srgb.greenComponent,
                                     blue: srgb.blueComponent, alpha: srgb.alphaComponent)
    }

    private func changedPixels(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep,
                               in rect: NSRect, matching tint: NSColor? = nil) -> Int {
        let scale = CGFloat(before.pixelsWide) / before.size.width
        let x = Int(ceil(rect.minX * scale))..<Int(max(ceil(rect.minX * scale), floor(rect.maxX * scale)))
        let y = Int(ceil(rect.minY * scale))..<Int(max(ceil(rect.minY * scale), floor(rect.maxY * scale)))
        var count = 0
        for row in y {
            let bitmapY = before.pixelsHigh - 1 - row
            for column in x {
                let color = after.colorAt(x: column, y: bitmapY)
                if (tint == nil || color == tint), color != before.colorAt(x: column, y: bitmapY) {
                    count += 1
                }
            }
        }
        return count
    }
}
