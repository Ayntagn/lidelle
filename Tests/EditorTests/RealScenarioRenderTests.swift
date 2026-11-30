import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditWorkspaceUI
import XCTest

final class RealScenarioRenderTests: TemporaryDirectoryTestCase {
    private static let go = """
    package main

    func process(n int) {
        run := func() {
            for i := 0; i < n; i++ {

    """ + (1...44).map { "            println(\"render\", \($0), i)\n" }.joined() + """
            }
        }
        run()
    }

    func finish() {
        println("done")
    }

    """

    @MainActor
    func testJumpExposesTargetFragmentBelowStickyScroll() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        let editor = fixture.editor
        let target = range(of: "println(\"render\", 22")
        try scroll(target, under: 0, in: editor)
        XCTAssertGreaterThanOrEqual(editor.stickyOverlay?.headers.count ?? 0, 2)
        editor.goToLine(TextCoordinateMap(Self.go).uiLine(atUTF16Offset: target.location))
        try assertExposed(target.location, in: editor)
    }

    @MainActor
    func testKeyboardOccurrenceNavigationRevealsTheNewSelection() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        let editor = fixture.editor
        let previous = range(of: "println(\"render\", 21")
        let target = NSRange(location: range(of: "println(\"render\", 22").location, length: "println".utf16.count)
        XCTAssertTrue(editor.selectUTF16Range(NSRange(location: previous.location, length: target.length)))
        try scroll(target, under: 0, in: editor)
        XCTAssertNil(editor.caretScreenRect(at: target.location))
        editor.addNextOccurrence()
        XCTAssertTrue(editor.multiEditCursors.contains(target))
        try assertExposed(target.location, in: editor)
    }

    @MainActor
    func testFindScopeDiagnosticsAndEOFRevealTheirActualFragments() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        let editor = fixture.editor
        let query = "println(\"render\", 22"
        let target = range(of: query)
        let eof = Self.go.utf16.count
        let hud = GlassSurfaceView()
        hud.frame = NSRect(x: 145, y: 8, width: 320, height: 66)
        editor.view.addSubview(hud)
        editor.findHUD = hud

        hud.frame.origin.x = 495
        try scroll(target, under: 40, in: editor)
        let originalScroll = editor.scrollView.contentView.bounds.origin
        editor.goToLine(TextCoordinateMap(Self.go).uiLine(atUTF16Offset: target.location))
        XCTAssertEqual(editor.scrollView.contentView.bounds.origin, originalScroll)
        hud.frame.origin.x = 145

        try scroll(target, under: 40, in: editor)
        XCTAssertNil(editor.caretScreenRect(at: target.location))
        XCTAssertTrue(editor.findNext(query))
        try assertExposed(target.location, in: editor, hud: hud)
        XCTAssertNotNil(editor.caretScreenRect(at: target.location))

        editor.textView.setSelectedRange(NSRange(location: eof, length: 0))
        try scroll(target, under: 40, in: editor)
        XCTAssertTrue(editor.findPrev(query))
        try assertExposed(target.location, in: editor, hud: hud)

        try scroll(target, under: 0, in: editor)
        let scope = try XCTUnwrap(editor.stickyOverlay?.headers.last)
        editor.jumpToScope(at: scope.utf16Offset)
        try assertExposed(scope.utf16Offset, in: editor, hud: hud)

        editor.toggleFold(at: 3)
        XCTAssertTrue(editor.paneFolds.isCollapsed(line: 3))
        let diagnostic = EditorDiagnostic(range: target, severity: .warning, message: "Repeated output", source: "go")
        editor.setDiagnostics([diagnostic], for: fixture.document.id, revision: fixture.document.revision)
        XCTAssertTrue(editor.selectUTF16Range(diagnostic.range))
        XCTAssertFalse(editor.paneFolds.isCollapsed(line: 3))
        try assertExposed(target.location, in: editor, hud: hud)

        editor.goToLine(TextCoordinateMap(Self.go).lineCount)
        XCTAssertEqual(editor.selectedUTF16Range.location, eof)
        try assertExposed(eof, in: editor, hud: hud)

        hud.frame.origin.x = 60
        let top = range(of: "package")
        editor.goToLine(1)
        try assertExposed(top.location, in: editor, hud: hud)
        XCTAssertGreaterThan(editor.scrollView.contentInsets.top, 0)
        hud.isHidden = true
        editor.notifyViewportOcclusionChanged()
        XCTAssertEqual(editor.scrollView.contentInsets.top, 0)
    }

    @MainActor
    func testCompactFindHUDAndDiskBannerLeaveCodeVisibleInShortPane() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        let editor = fixture.editor
        let pane = EditorPaneViewController(id: fixture.documents.paneTree.focusedPaneID, editor: editor,
                                            workspace: WorkspaceService(events: fixture.events))
        mount([pane.view], in: fixture.window)
        fixture.window.setContentSize(NSSize(width: 200, height: 120))
        pane.showDiskState(.changed)
        let hud = GlassSurfaceView()
        pane.mountFindSurface(hud, height: 66) { _ in }
        pane.view.layoutSubtreeIfNeeded()
        let target = range(of: "println(\"render\", 22")
        try scroll(target, under: 0, in: editor)
        XCTAssertLessThan(hud.bounds.height, 66)
        XCTAssertLessThanOrEqual(editor.stickyOverlay?.headers.count ?? 0, 1)
        XCTAssertTrue(editor.selectUTF16Range(target))
        try assertExposed(target.location, in: editor, hud: hud)
    }

    @MainActor
    func testRegexReplacementWithViewportAidsAndOneSharedUndo() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        let editor = fixture.editor
        let leftID = fixture.documents.paneTree.focusedPaneID
        let peer = fixture.split(.sideBySide)
        let workspace = WorkspaceService(events: fixture.events)
        let pane = EditorPaneViewController(id: leftID, editor: editor, workspace: workspace)
        let otherPane = EditorPaneViewController(id: fixture.documents.paneTree.focusedPaneID, editor: peer, workspace: workspace)
        mount([pane.view, otherPane.view], in: fixture.window)
        pane.showDiskState(.changed)
        let hud = GlassSurfaceView()
        pane.mountFindSurface(hud, height: 66) { _ in }
        await nextTurn()
        pane.view.layoutSubtreeIfNeeded()
        let target = range(of: "println(\"render\", 22")
        try scroll(target, under: 88, in: editor)
        XCTAssertGreaterThan(editor.stickyOverlay?.headers.count ?? 0, 0)
        XCTAssertTrue(editor.paneFolds.regions[3] != nil)
        let line = TextCoordinateMap(Self.go).uiLine(atUTF16Offset: target.location)
        editor.setDiagnostics([.init(range: target, severity: .error, message: "Check argument")],
                              for: fixture.document.id, revision: fixture.document.revision)
        XCTAssertEqual(editor.lineNumbers?.diagnosticSeverities[line], .error)
        editor.setInlineBlame("Original scope · 中文", for: fixture.document.id,
                              revision: fixture.document.revision, line: line) {}
        XCTAssertNotNil((editor.textView as? EditorTextView)?.inlineBlame)
        let banner = try XCTUnwrap(pane.diskBanner)
        XCTAssertFalse(banner.isHidden)
        XCTAssertFalse(banner.frame.intersects(hud.frame))
        let query = #"println\("render", (\d+), i\)"#
        XCTAssertEqual(editor.countOverviewFind(query, caseSensitive: true, regex: true), 44)
        XCTAssertTrue(editor.overviewBar?.ticks.contains { $0 & EditorOverviewBarView.find != 0 } == true)

        XCTAssertTrue(editor.findNext(query, regex: true))
        XCTAssertTrue(editor.replaceCurrent(query, with: "emit($1, i)", regex: true))
        XCTAssertTrue(peer.displayedText.contains("emit(1, i)"))
        XCTAssertNil((editor.textView as? EditorTextView)?.inlineBlame)
        let beforeAll = peer.displayedText
        XCTAssertEqual(editor.replaceAll("[", with: "unreachable", regex: true), 0)
        XCTAssertFalse(editor.replaceCurrent("[", with: "unreachable", regex: true))
        XCTAssertEqual(peer.displayedText, beforeAll)
        XCTAssertEqual(editor.replaceAll(query, with: "emit($1, i)", regex: true), 43)
        XCTAssertTrue(peer.displayedText.contains("emit(44, i)"))
        XCTAssertFalse(peer.displayedText.contains("println(\"render\""))
        XCTAssertTrue(peer.textView.textStorage === editor.textView.textStorage)
        let undo = try XCTUnwrap(peer.textView.undoManager)
        undo.undo()
        XCTAssertEqual(editor.displayedText, beforeAll)
        undo.undo()
        XCTAssertEqual(editor.displayedText, Self.go)

        // The engine enumerates empty matches against one immutable snapshot.
        let zeroWidth = #"(?=println\("render")"#
        XCTAssertEqual(editor.replaceAll(zeroWidth, with: "/* ↑ */ ", regex: true), 44)
        XCTAssertEqual(peer.displayedText.components(separatedBy: "/* ↑ */ ").count - 1, 44)
        undo.undo()
        XCTAssertEqual(peer.displayedText, Self.go)
    }

    @MainActor
    func testNestedGoKeepsGlyphInkThroughScrollResizeThemeAndGlassChanges() async throws {
        let fixture = try await goFixture()
        defer { fixture.close() }
        var editors = [fixture.editor]
        let menu = GlassSurfaceView(reduceTransparency: { fixture.transparency.reduced })
        let down = range(of: "println(\"render\", 31")
        let up = range(of: "println(\"render\", 12")

        for paneCount in 1...3 {
            if paneCount == 2 { editors.append(fixture.split(.sideBySide)) }
            if paneCount == 3 { editors.append(fixture.split(.stacked)) }
            fixture.window.setContentSize(NSSize(width: 880, height: 380))
            mount(editors.map(\.view), in: fixture.window)
            fixture.transparency.reduced = false
            fixture.theme.refresh()
            fixture.window.appearance = NSAppearance(named: .aqua)
            fixture.settings.glassSurfaceMode = .opaqueEditor
            menu.surfaceMode = .opaqueEditor
            await nextTurn()

            for editor in editors {
                try scroll(range(of: "package"), under: 8, in: editor)
                try assertGlyphInk(in: editor, stage: "\(paneCount) panes at top")
                try scroll(down, under: 0, in: editor)
                XCTAssertGreaterThan(editor.stickyOverlay?.headers.count ?? 0, 0)
                try assertGlyphInk(in: editor, stage: "\(paneCount) panes scrolled down")
                try scroll(up, under: 0, in: editor)
                try assertGlyphInk(in: editor, stage: "\(paneCount) panes scrolled up")
            }

            fixture.window.setContentSize(NSSize(width: 770, height: 300))
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            for editor in editors { try assertGlyphInk(in: editor, stage: "\(paneCount) panes resized") }
            let head = try XCTUnwrap(editors.first)
            menu.removeFromSuperview()
            head.view.addSubview(menu)
            menu.frame = NSRect(x: head.view.bounds.maxX - 122, y: 4, width: 104, height: 24)
            for mode in GlassSurfaceMode.allCases {
                fixture.window.appearance = NSAppearance(named: .darkAqua)
                fixture.settings.glassSurfaceMode = mode
                menu.surfaceMode = mode
                await nextTurn()
                XCTAssertEqual(menu.isOpaqueSurface, mode == .opaqueEditor)
                for editor in editors { try assertGlyphInk(in: editor, stage: "\(paneCount) panes dark \(mode)") }
            }
            fixture.transparency.reduced = true
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
            await nextTurn()
            XCTAssertTrue(menu.isOpaqueSurface)
            XCTAssertFalse(fixture.theme.usesTranslucentEditor)
            for editor in editors { try assertGlyphInk(in: editor, stage: "\(paneCount) panes Reduce Transparency") }
        }

        let editor = fixture.editor
        let chrome = try [XCTUnwrap(editor.stickyOverlay), XCTUnwrap(editor.lineNumbers),
                          XCTUnwrap(editor.overviewBar)] as [NSView]
        for view in chrome { try assertDrawDoesNotTouchOutsideBounds(view) }
    }

    @MainActor
    private func goFixture() async throws -> GoFixture {
        _ = NSApplication.shared
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let name = "RealScenarioRenderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let settings = ModuleSettingsStore(defaults: defaults, events: events)
        settings.inlineBlameEnabled = true
        let transparency = Transparency()
        let theme = ThemeManager(settings: settings, catalog: ThemeCatalog(), reduceTransparency: { transparency.reduced },
                                 increaseContrast: { false })
        let url = directory.appendingPathComponent("nested.go")
        try Self.go.write(to: url, atomically: true, encoding: .utf8)
        let document = try documents.openFile(url: url, inNewTab: true)
        let registry = EditorPresentationRegistry(documents: documents, events: events)
        let paneID = documents.paneTree.focusedPaneID
        let editor = EditorViewController(documents: documents, events: events, paneID: paneID, presentations: registry,
                                          themeManager: theme, settings: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor.view
        await nextTurn()
        editor.view.layoutSubtreeIfNeeded()
        let offset = range(of: "println(\"render\", 22").location
        let syntax = registry.presentation(for: document).syntax
        for _ in 0..<200 {
            if syntax.stickyHeaders(for: document, at: offset).count >= 2 {
                return GoFixture(window: window, editor: editor, events: events, documents: documents,
                                 registry: registry, document: document, settings: settings, theme: theme,
                                 transparency: transparency, defaults: defaults, defaultsName: name)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        window.close()
        defaults.removePersistentDomain(forName: name)
        throw RenderFailure.parserDidNotPublishScopes
    }

    private enum RenderFailure: Error { case parserDidNotPublishScopes }
    private final class Transparency { var reduced = false }

    @MainActor
    private struct GoFixture {
        let window: NSWindow
        let editor: EditorViewController
        let events: EventBus
        let documents: DocumentStore
        let registry: EditorPresentationRegistry
        let document: Document
        let settings: ModuleSettingsStore
        let theme: ThemeManager
        let transparency: Transparency
        let defaults: UserDefaults
        let defaultsName: String

        func split(_ axis: SplitAxis) -> EditorViewController {
            documents.updatePaneTree { $0.splitFocused(axis: axis) }
            return EditorViewController(documents: documents, events: events, paneID: documents.paneTree.focusedPaneID,
                                        presentations: registry, themeManager: theme, settings: settings)
        }

        func close() {
            window.close()
            defaults.removePersistentDomain(forName: defaultsName)
        }
    }

    private func range(of text: String) -> NSRange { (Self.go as NSString).range(of: text) }

    @MainActor
    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private func mount(_ editors: [NSView], in window: NSWindow) {
        editors.forEach { $0.removeFromSuperview() }
        guard editors.count > 1 else {
            window.contentView = editors.first
            return
        }
        let sideBySide = NSSplitView(frame: window.contentLayoutRect)
        sideBySide.isVertical = true
        sideBySide.dividerStyle = .thin
        sideBySide.addArrangedSubview(editors[0])
        let stack: NSSplitView?
        if editors.count == 2 {
            stack = nil
            sideBySide.addArrangedSubview(editors[1])
        } else {
            let nested = NSSplitView(frame: window.contentLayoutRect)
            nested.dividerStyle = .thin
            nested.addArrangedSubview(editors[1])
            nested.addArrangedSubview(editors[2])
            sideBySide.addArrangedSubview(nested)
            stack = nested
        }
        window.contentView = sideBySide
        sideBySide.adjustSubviews()
        sideBySide.setPosition(sideBySide.bounds.width / 2, ofDividerAt: 0)
        if let stack {
            stack.adjustSubviews()
            stack.setPosition(stack.bounds.height / 2, ofDividerAt: 0)
        }
        sideBySide.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func assertGlyphInk(in editor: EditorViewController, stage: String) throws {
        let view = editor.view
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds), stage)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scroll = editor.scrollView.frame
        let gutter = try XCTUnwrap(editor.lineNumbers)
        let overview = try XCTUnwrap(editor.overviewBar)
        let top = max(scroll.minY, editor.stickyOverlay?.frame.maxY ?? 0)
        let bottom = min(scroll.maxY, top + 100)
        let rows = Int((top + 3) * scale)..<Int(bottom * scale)

        func inkRows(from x1: CGFloat, to x2: CGFloat, against background: CGFloat, rows: Range<Int>) -> Int {
            let columns = Int(x1 * scale)..<Int(x2 * scale)
            let backgroundX = Int(background * scale)
            return rows.filter { y in
                let sample = bitmap.colorAt(x: backgroundX, y: y)
                return columns.filter { bitmap.colorAt(x: $0, y: y) != sample }.count >= 3
            }.count
        }

        XCTAssertGreaterThan(inkRows(from: scroll.minX + 12, to: min(scroll.maxX - 8, scroll.minX + 165),
                                    against: scroll.maxX - 3, rows: rows), 5, "Go glyphs below Sticky Scroll, \(stage)")
        XCTAssertGreaterThan(inkRows(from: 7, to: gutter.frame.maxX - 5, against: 1, rows: rows), 5,
                             "Gutter line numbers, \(stage)")
        XCTAssertGreaterThan(inkRows(from: overview.frame.minX + 3, to: overview.frame.maxX - 2,
                                    against: overview.frame.minX, rows: 0..<bitmap.pixelsHigh), 1,
                             "Overview viewport indicator, \(stage)")
    }

    @MainActor
    private func assertDrawDoesNotTouchOutsideBounds(_ view: NSView) throws {
        let width = Int(ceil(view.bounds.width))
        let height = Int(ceil(view.bounds.height))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width + 12, pixelsHigh: height + 12,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
        context.cgContext.scaleBy(x: 1, y: -1)
        let canvas = NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        NSColor.magenta.setFill()
        canvas.fill()
        let sentinel = bitmap.colorAt(x: width + 4, y: height + 4)
        view.draw(canvas)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertEqual(bitmap.colorAt(x: width + 4, y: 2), sentinel)
        XCTAssertEqual(bitmap.colorAt(x: 2, y: height + 4), sentinel)
    }

    @MainActor
    private func scroll(_ target: NSRange, under distance: CGFloat, in editor: EditorViewController) throws {
        let text = try XCTUnwrap(editor.textView as? EditorTextView)
        let container = try XCTUnwrap(text.textContainer)
        text.layoutManager?.ensureLayout(for: container)
        let anchor = try XCTUnwrap(text.anchorRect(atUTF16Offset: target.location))
        let clip = editor.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: anchor.minY - distance))
        editor.scrollView.reflectScrolledClipView(clip)
        editor.syntaxViewportChanged()
        editor.view.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func assertExposed(_ offset: Int, in editor: EditorViewController, hud: NSView? = nil,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let text = try XCTUnwrap(editor.textView as? EditorTextView, file: file, line: line)
        let clip = editor.scrollView.contentView
        let anchor = text.convert(try XCTUnwrap(text.anchorRect(atUTF16Offset: offset), file: file, line: line),
                                  to: editor.view)
        let visible = clip.convert(clip.bounds, to: editor.view)
        XCTAssertTrue(visible.insetBy(dx: -1, dy: -1).contains(anchor),
                      "Target \(anchor) outside clip \(visible)", file: file, line: line)
        if let sticky = editor.stickyOverlay {
            XCTAssertFalse(sticky.frame.intersects(anchor),
                           "Target \(anchor) overlaps Sticky Scroll \(sticky.frame)", file: file, line: line)
        }
        if let hud {
            let occlusion = hud.convert(hud.bounds, to: editor.view)
            XCTAssertFalse(occlusion.intersects(anchor),
                           "Target \(anchor) overlaps Find \(occlusion)", file: file, line: line)
        }
    }
}
