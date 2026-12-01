import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
@testable import LiteEditPluginReviewWindow
import LiteEditWorkspaceUI
import LiteEditGit
import LiteEditLSP
@testable import LiteEditPluginLanguageSupport
@testable import LiteEditPluginSourceControl
@testable import LiteEditApp
import XCTest

@MainActor
final class ReviewWindowTests: XCTestCase {
    func testReviewDescriptorIsColdAtStartup() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let id = ModuleID.reviewWindow.rawValue
        XCTAssertNotNil(coordinator.modules.descriptor(for: id))
        XCTAssertFalse(coordinator.modules.isActive(id: id))
        XCTAssertTrue(coordinator.commands.searchCommands(query: "floating review").contains { $0.id == .openReviewWindow })
        XCTAssertTrue(coordinator.commands.searchCommands(query: "浮动审查小窗").contains { $0.id == .openReviewWindow })
        XCTAssertTrue(coordinator.commands.execute(.openReviewWindow))
        try await waitUntil { self.module(in: coordinator)?.panels.count == 1 }
    }

    func testGeometryClampsAtAllEdgesAndOnASmallNegativeScreen() {
        let screen = NSRect(x: -1_440, y: 40, width: 1_400, height: 830)
        for x in [screen.minX - 50, screen.maxX + 50] {
            for y in [screen.minY - 50, screen.maxY + 50] {
                let result = ReviewWindowGeometry.placement(anchor: NSRect(x: x, y: y, width: 10, height: 10),
                                                            visibleFrame: screen)
                XCTAssertEqual(result.size, NSSize(width: 620, height: 420))
                XCTAssertTrue(screen.contains(result))
            }
        }
        let tiny = NSRect(x: -420, y: -250, width: 290, height: 190)
        let result = ReviewWindowGeometry.placement(anchor: screen, visibleFrame: tiny)
        XCTAssertEqual(result, tiny)
        XCTAssertEqual(ReviewWindowGeometry.minimum(in: tiny), tiny.size)
        XCTAssertEqual(ReviewWindowGeometry.screenIndex(for: tiny, screens: [screen, NSRect(x: 0, y: 0, width: 1200, height: 900)]), 0)
    }

    func testViewAndLanguageMenuBindingsAreUnique() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        let delegate = AppDelegate()
        delegate.buildMenu()

        func actions(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in item.submenu.map(actions(in:)) ?? [item] }
        }
        let items = actions(in: try XCTUnwrap(NSApp.mainMenu))
        for (id, key, modifiers) in [
            (CommandID.openReviewWindow, "r", NSEvent.ModifierFlags([.control, .command])),
            (.goToDefinition, "j", [.control, .command]),
            (.peekDefinition, "j", [.option, .command]),
            (.findReferences, "j", [.control, .shift]),
            (.renameSymbol, "e", [.control, .command]),
            (.completeCode, " ", .control),
            (EditorZoom.inwards.command, "=", .command),
            (EditorZoom.outwards.command, "-", .command),
            (EditorZoom.actualSize.command, "0", .command),
            (.promoteReviewWindow, "\r", .command),
            (.pinReviewWindow, "t", [.shift, .command]),
            (.toggleReviewEditLock, "e", .command),
            (.goBack, "-", .control),
            (.goForward, "-", [.control, .shift]),
        ] {
            let matches = items.filter { $0.keyEquivalent.lowercased() == key && $0.keyEquivalentModifierMask == modifiers }
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(matches.first?.representedObject as? CommandID, id)
        }
    }

    func testKeyFocusedReviewZoomsSourceAndDiffAndReleasesOpaqueBackdrop() async throws {
        let coordinator = try workspace()
        defer { coordinator.settings.resetZoom(); coordinator.window?.close() }
        coordinator.showWindow(nil)
        let url = try file("zoom.swift", "let answer = 42\n")
        _ = try coordinator.openFileInPane(url, inNewTab: true)
        coordinator.showReview(.source([location(url, line: 0)], selected: 0), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        let editor = try XCTUnwrap(review.visibleEditor)
        let storage = try XCTUnwrap(editor.textView.textStorage)
        let gutter = try XCTUnwrap(editor.lineNumbers)
        let defaultWidth = gutter.requestedWidth
        let color = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let selection = NSRange(location: 4, length: 6)
        editor.textView.setSelectedRange(selection)
        review.panel.makeKeyAndOrderFront(nil)
        review.panel.sendEvent(try key(24, flags: [.command, .shift], characters: "+", panel: review.panel))
        XCTAssertEqual(coordinator.settings.editorFontSize, 14)
        XCTAssertEqual((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, color)
        XCTAssertEqual(editor.selectedUTF16Range, selection)
        XCTAssertGreaterThan(gutter.requestedWidth, defaultWidth)

        let root = try XCTUnwrap(review.panel.contentView)
        XCTAssertFalse(root.subviews.contains { $0 is NSVisualEffectView })
        coordinator.settings.glassSurfaceMode = .translucentGlass
        weak let backdrop = root.subviews.compactMap { $0 as? NSVisualEffectView }.first
        XCTAssertEqual(backdrop != nil, coordinator.themeManager.usesTranslucentEditor)
        coordinator.settings.glassSurfaceMode = .opaqueEditor
        XCTAssertFalse(root.subviews.contains { $0 is NSVisualEffectView })
        XCTAssertTrue(review.panel.isOpaque)

        coordinator.showReview(.diff(title: "Review diff", subtitle: nil) {
            let changes = try await DiskComparison.diff(disk: "let answer = 1\n", local: "let answer = 42\n")
            return ReviewDiffContent(sections: changes.map { DiffSection(file: $0) })
        }, from: coordinator.activeEditor.view)
        try await waitUntil { review.diffViewer?.changedFilePaths.isEmpty == false }
        let viewer = try XCTUnwrap(review.diffViewer)
        let table = try XCTUnwrap(visibleDescendants(of: viewer.view).compactMap { $0 as? NSTableView }.first)
        let rowHeight = table.rowHeight
        review.panel.sendEvent(try key(78, flags: [.command, .numericPad], characters: "-", panel: review.panel))
        XCTAssertEqual(coordinator.settings.editorFontSize, 13)
        XCTAssertLessThan(table.rowHeight, rowHeight)
        review.panel.sendEvent(try key(69, flags: [.command, .numericPad], characters: "+", panel: review.panel))
        XCTAssertEqual(table.rowHeight, rowHeight)
        review.panel.sendEvent(try key(82, flags: [.command, .numericPad], characters: "0", panel: review.panel))
        XCTAssertEqual(coordinator.settings.editorFontSize, 13)
    }

    func testReviewSourceFillsThePanelBelowOneButtonlessTitleStrip() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let source = try file("strip.swift", "// First line\nlet answer = 42\n")
        _ = try coordinator.openFileInPane(source, inNewTab: true)
        coordinator.showReview(.source([location(source, line: 1)], selected: 0), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        let root = try XCTUnwrap(review.panel.contentView)
        let editor = try XCTUnwrap(review.visibleEditor)
        let visibleViews = visibleDescendants(of: root)
        XCTAssertFalse(visibleViews.contains { $0 is NSButton })
        let editorFrame = editor.view.convert(editor.view.bounds, to: root)
        let titleStripHeight = root.bounds.maxY - editorFrame.maxY
        XCTAssertTrue((26...28).contains(titleStripHeight), "Found a \(titleStripHeight) pt gap above the editor")
        XCTAssertEqual(editorFrame.minX, root.bounds.minX)
        XCTAssertEqual(editorFrame.maxX, root.bounds.maxX)
        XCTAssertEqual(editorFrame.minY, root.bounds.minY)
        let title = try XCTUnwrap(visibleViews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "strip.swift:2" })
        let close = try XCTUnwrap(review.panel.standardWindowButton(.closeButton))
        XCTAssertEqual(title.convert(title.bounds, to: nil).midY, close.convert(close.bounds, to: nil).midY, accuracy: 2)
        let strip = try XCTUnwrap((review.panel as? ReviewPanel)?.titleStrip)
        XCTAssertTrue(title.isDescendant(of: strip))
        XCTAssertEqual(strip.convert(strip.bounds, to: root).minY, editorFrame.maxY)
        XCTAssertEqual(strip.bounds.width, root.bounds.width)
    }

    func testReviewTitleStripForwardsLeftMouseDownToNativeDrag() throws {
        _ = NSApplication.shared
        let panel = DragRecordingReviewPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 330),
                                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                             backing: .buffered, defer: true)
        let content = try XCTUnwrap(panel.contentView)
        let strip = ReviewTitleStrip(frame: NSRect(x: 0, y: content.bounds.maxY - 27, width: content.bounds.width, height: 27))
        content.addSubview(strip)
        panel.titleStrip = strip
        let titlePoint = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        let titleDown = try mouseDown(.leftMouseDown, at: titlePoint, in: panel)
        panel.sendEvent(titleDown)
        XCTAssertTrue(panel.dragEvent === titleDown)

        panel.dragEvent = nil
        let codePoint = content.convert(NSPoint(x: content.bounds.midX, y: content.bounds.midY), to: nil)
        panel.sendEvent(try mouseDown(.leftMouseDown, at: codePoint, in: panel))
        XCTAssertNil(panel.dragEvent)

        let close = try XCTUnwrap(panel.standardWindowButton(.closeButton))
        close.isEnabled = false
        let closePoint = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
        panel.sendEvent(try mouseDown(.leftMouseDown, at: closePoint, in: panel))
        XCTAssertNil(panel.dragEvent)
    }

    func testReviewTitleMenuShowsShortcutsAndControlsPinAndEditState() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let source = try file("menu.swift", "one\ntwo\nthree\n")
        _ = try coordinator.openFileInPane(source, inNewTab: true)
        coordinator.showReview(.source((0..<3).map { location(source, line: $0) }, selected: 1), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        let strip = try XCTUnwrap((review.panel as? ReviewPanel)?.titleStrip)
        let point = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        let rightClick = try mouseDown(.rightMouseDown, at: point, in: review.panel)
        let menu = try XCTUnwrap(strip.menu(for: rightClick))
        for (title, key, flags, enabled) in [
            ("Open in Main Pane", "\r", NSEvent.ModifierFlags.command, true),
            ("Quick Edit", "e", .command, true),
            ("Pin Always on Top", "t", [.command, .shift], true),
            ("Review Back", "-", .control, false),
            ("Review Forward", "-", [.control, .shift], false),
            ("Previous Review Result", "\u{F700}", [.control, .command], true),
            ("Next Review Result", "\u{F701}", [.control, .command], true),
        ] {
            let item = try XCTUnwrap(menu.item(withTitle: L10n.text(title)))
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, flags)
            XCTAssertEqual(item.isEnabled, enabled)
        }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: L10n.text("Pin Always on Top")))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: L10n.text("Quick Edit")))
        XCTAssertTrue(review.isPinned)
        XCTAssertTrue(review.visibleEditor?.isDocumentEditable == true)
        let title = try XCTUnwrap(strip.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(title.stringValue, "menu.swift:2 · 2/3 · \(L10n.text("Pinned")) · \(L10n.text("Editable"))")
        let updated = try XCTUnwrap(strip.menu(for: rightClick))
        XCTAssertNotNil(updated.item(withTitle: L10n.text("Read-Only")))
        XCTAssertNotNil(updated.item(withTitle: L10n.text("Unpin Review Window")))
    }

    func testReviewHistoryAndResultsUsePanelShortcuts() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let first = try file("first.swift", "one\ntwo\nthree\n")
        let second = try file("second.swift", "four\n")
        _ = try coordinator.openFileInPane(first, inNewTab: true)
        _ = try coordinator.openFileInPane(second, inNewTab: true)
        coordinator.showReview(.source((0..<3).map { location(first, line: $0) }, selected: 1), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        let plugin = try XCTUnwrap(coordinator.reviewWindow)

        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
            XCTAssertTrue(review.handleKey(try key(code, flags: flags, panel: review.panel)))
        }

        try press(125, [.control, .command])
        XCTAssertEqual(review.resultPosition, "3 / 3")
        try press(126, [.control, .command])
        XCTAssertEqual(review.resultPosition, "2 / 3")
        try press(14, .command)
        XCTAssertTrue(review.visibleEditor?.isDocumentEditable == true)
        XCTAssertTrue(plugin.handleKey(try key(125, flags: .option, panel: review.panel), in: review.panel))
        XCTAssertEqual(review.resultPosition, "3 / 3")
        try press(126, .option)
        XCTAssertEqual(review.resultPosition, "2 / 3")

        coordinator.showReview(.source([location(second, line: 0)], selected: 0), from: coordinator.activeEditor.view)
        XCTAssertEqual(review.visibleEditor?.displayedText, "four\n")
        XCTAssertFalse(review.handleKey(try key(125, flags: .option, panel: review.panel)))
        try press(27, .control)
        XCTAssertEqual(review.visibleEditor?.displayedText, "one\ntwo\nthree\n")
        XCTAssertEqual(review.resultPosition, "2 / 3")
        try press(27, [.control, .shift])
        XCTAssertEqual(review.visibleEditor?.displayedText, "four\n")
        try press(33, .command)
        XCTAssertEqual(review.resultPosition, "2 / 3")
        try press(30, .command)
        XCTAssertEqual(review.visibleEditor?.displayedText, "four\n")
        XCTAssertTrue(plugin.validate(.goBack, in: review.panel) == true)
        XCTAssertTrue(plugin.run(.goBack, in: review.panel))
        XCTAssertEqual(review.resultPosition, "2 / 3")
        XCTAssertTrue(plugin.run(.goForward, in: review.panel))
        XCTAssertEqual(review.visibleEditor?.displayedText, "four\n")
    }

    func testReviewCommandsAreRegisteredAndRunInTheTargetPanel() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let commands = coordinator.commands
        for (id, title, shortcut) in [
            (CommandID.pinReviewWindow, "Pin Review Window", "⇧⌘T"),
            (.promoteReviewWindow, "Promote Review Window", "⌘↩"),
            (.toggleReviewEditLock, "Toggle Review Edit Lock", "⌘E"),
        ] {
            XCTAssertEqual(commands.descriptor(for: id)?.title, L10n.text(title))
            XCTAssertEqual(commands.descriptor(for: id)?.shortcutDisplay, shortcut)
            XCTAssertFalse(commands.isEnabled(id))
        }
        coordinator.reviewActiveDocument()
        let review = try await panel(in: coordinator)
        let plugin = try XCTUnwrap(coordinator.reviewWindow)
        XCTAssertNil(plugin.validate(.pinReviewWindow, in: try XCTUnwrap(coordinator.window)))
        XCTAssertTrue(commands.hasBinding(for: .pinReviewWindow))
        XCTAssertTrue(plugin.validate(.pinReviewWindow, in: review.panel) == true)
        XCTAssertTrue(plugin.run(.pinReviewWindow, in: review.panel))
        XCTAssertTrue(review.isPinned)
        XCTAssertTrue(plugin.run(.toggleReviewEditLock, in: review.panel))
        XCTAssertTrue(review.visibleEditor?.isDocumentEditable == true)
    }

    func testBackgroundTabPopOutSharesStorageWithoutChangingSelectionOrMRU() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let text = (1...240).map { "Line \($0) " + String(repeating: "wrap ", count: 30) }.joined(separator: "\n")
        let url = try file("notes.txt", text)
        let background = try coordinator.openFileInPane(url, inNewTab: true)
        let paneID = coordinator.editorLayout.focusedPaneID
        let main = coordinator.activeEditor
        let offset = (text as NSString).range(of: "Line 160").location
        let state = viewport(at: offset, top: offset, fraction: 0.25)
        main.setViewportState(state, for: background.id)
        let shared = try XCTUnwrap(main.textView.textStorage)
        coordinator.newDocument()
        let before = coordinator.editorLayout
        let action = try XCTUnwrap(coordinator.focusedPane.tabBar.menuActions?(.document(background.id))
            .first { $0.title == L10n.text("Pop Out to Review Window") })
        action.perform()
        let review = try await panel(in: coordinator)
        let editor = try XCTUnwrap(review.visibleEditor)
        try await waitUntil { editor.selectedUTF16Range.location == offset }
        XCTAssertTrue(editor.textView.textStorage === shared)
        XCTAssertEqual(coordinator.editorLayout, before)
        XCTAssertNotEqual(main.textView.layoutManager, editor.textView.layoutManager)
        XCTAssertFalse(editor.isDocumentEditable)

        coordinator.selectTab(.document(background.id), in: paneID)
        editor.setTextSettings(EditorTextSettings(wrapsLines: false))
        XCTAssertTrue(main.textSettings.wrapsLines)
        XCTAssertFalse(editor.textSettings.wrapsLines)
        _ = main.selectUTF16Range(NSRange(location: 0, length: 0))
        XCTAssertNotEqual(main.selectedUTF16Range, editor.selectedUTF16Range)
        XCTAssertFalse(main.paneFolds === editor.paneFolds)
    }

    func testDeferredBackgroundTabLoadsIntoTheSharedPresentation() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let original = DocumentStore(events: EventBus())
        let urls = try (0..<17).map { try file("restored\($0).txt", "first line\nsecond line\n") }
        for url in urls { _ = try original.openFile(url: url, inNewTab: true) }
        coordinator.documents.restoreSessionLayout(SessionSnapshot(folder: nil, files: urls, activeFile: urls.last, cursors: [:],
            windowZoomed: false, layout: original.makeSessionLayout(caretOffsets: [:])))
        let document = try XCTUnwrap(coordinator.documents.documents.first { $0.fileURL == urls[0] })
        XCTAssertFalse(document.isContentLoaded)
        let originalTree = coordinator.editorLayout
        coordinator.activeEditor.setViewportState(.init(caretOffset: 11), for: document.id)
        coordinator.reviewTab(document.id, in: originalTree.focusedPaneID)
        let review = try await panel(in: coordinator)
        let editor = try XCTUnwrap(review.visibleEditor)
        try await waitUntil { editor.selectedUTF16Range.location == 11 }
        XCTAssertEqual(review.currentLiveDocumentID, document.id)
        XCTAssertEqual(coordinator.editorLayout, originalTree)
        coordinator.selectTab(.document(document.id), in: originalTree.focusedPaneID)
        XCTAssertTrue(coordinator.activeEditor.textView.textStorage === editor.textView.textStorage)
    }

    func testReadOnlySurvivesExternalRevisionAndQuickEditSharesOneUndo() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        XCTAssertTrue(coordinator.commands.execute(.openReviewWindow))
        let review = try await panel(in: coordinator)
        let editor = try XCTUnwrap(review.visibleEditor)
        let main = coordinator.activeEditor
        let insert = EditorTextEdit(range: NSRange(location: 0, length: 0), newText: "blocked")
        XCTAssertFalse(editor.applyTextEdits([insert], to: document.id, revision: document.revision, actionName: "Blocked"))
        XCTAssertFalse(coordinator.reviewWindow?.validate(.formatDocument, in: review.panel) ?? true)
        XCTAssertFalse(coordinator.reviewWindow?.validate(.save, in: review.panel) ?? true)
        coordinator.documents.updateContent(id: document.id, content: "Shared ")
        XCTAssertFalse(editor.isDocumentEditable)
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        input.insertText("blocked", replacementRange: NSRange(location: 7, length: 0))
        XCTAssertEqual(main.displayedText, "Shared ")

        XCTAssertTrue(review.handleKey(try key(14, flags: .command, panel: review.panel)))
        XCTAssertTrue(editor.isDocumentEditable)
        XCTAssertTrue(coordinator.reviewWindow?.validate(.save, in: review.panel) == true)
        XCTAssertTrue(main.textView.undoManager === editor.textView.undoManager)
        input.insertText("live", replacementRange: NSRange(location: 7, length: 0))
        XCTAssertEqual(main.displayedText, "Shared live")
        XCTAssertEqual(coordinator.documents.activeDocument?.revision, document.revision + 2)
        XCTAssertEqual(coordinator.documents.activeDocument?.isModified, true)

        XCTAssertTrue(review.handleKey(try key(37, flags: [.option, .command], panel: review.panel)))
        input.undo(nil)
        XCTAssertEqual(main.displayedText, "Shared live")
        main.textView.undoManager?.undo()
        XCTAssertEqual(editor.displayedText, "Shared ")
        XCTAssertFalse(main.textView.undoManager?.canUndo ?? true)
    }

    func testSnapshotResultsSwitchWithoutAddingTabsOrSessionEntries() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        coordinator.hasRestoredSession = true
        coordinator.saveSession()
        let before = coordinator.editorLayout
        let session = coordinator.sessions.load()
        let text = (0..<6_000).map { "L\($0) " + String(repeating: "x", count: 51) }.joined(separator: "\n")
        let url = try file("unopened.txt", text)
        let locations = (0..<8).map { location(url, line: 4_000 + $0) }
        coordinator.showReview(.source(locations, selected: 1), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        XCTAssertEqual(review.resultPosition, L10n.format("%ld / %ld", 2, 8))
        let editor = try XCTUnwrap(review.visibleEditor)
        XCTAssertFalse(editor.isDocumentEditable)
        XCTAssertNil(review.currentLiveDocumentID)
        XCTAssertTrue(editor.displayedText.contains("L4001 "))
        XCTAssertGreaterThan(editor.reviewFirstLine, 1)
        XCTAssertLessThanOrEqual(editor.displayedText.utf8.count, ReviewSnapshot.byteLimit)
        review.nextResult()
        try await waitUntil { review.visibleEditor != nil }
        XCTAssertEqual(review.resultPosition, L10n.format("%ld / %ld", 3, 8))
        review.previousResult()
        try await waitUntil { review.visibleEditor != nil }
        XCTAssertEqual(review.resultPosition, L10n.format("%ld / %ld", 2, 8))
        coordinator.saveSession()
        XCTAssertEqual(coordinator.editorLayout, before)
        XCTAssertNil(coordinator.documents.documents.first { $0.fileURL == url })
        XCTAssertEqual(coordinator.sessions.load().files, session.files)
        XCTAssertEqual(coordinator.sessions.load().activeFile, session.activeFile)
    }

    func testReviewEditShortcutOffersToPromoteAnUnopenedFile() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let url = try file("snapshot.txt", "first\nsecond\n")
        coordinator.showReview(.source([location(url, line: 1)], selected: 0), from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator)
        review.panel.sendEvent(try key(14, flags: .command, panel: review.panel))
        let sheet = try XCTUnwrap(review.panel.attachedSheet)
        XCTAssertFalse(review.visibleEditor?.isDocumentEditable ?? true)
        XCTAssertFalse(coordinator.documents.documents.contains { $0.fileURL == url })
        review.panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await waitUntil { coordinator.documents.activeDocument?.fileURL == url }
        try await waitUntil { coordinator.activeEditor.selectedUTF16Range.location == 6 }
        XCTAssertNil(review.visibleEditor)
    }

    func testPinReuseHistoryBoundAndWorkspaceTeardown() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        let target = ReviewLocation(documentID: document.id, url: nil)
        coordinator.showReview(.source([target], selected: 0), from: coordinator.activeEditor.view)
        let first = try await panel(in: coordinator)
        for _ in 0..<38 { coordinator.showReview(.source([target], selected: 0), from: coordinator.activeEditor.view) }
        XCTAssertEqual(first.historyCount, 32)
        first.goBack()
        first.goForward()
        XCTAssertTrue(first.handleKey(try key(17, flags: [.command, .shift], panel: first.panel)))
        XCTAssertEqual(first.panel.level, .floating)
        coordinator.showReview(.source([target], selected: 0), from: coordinator.activeEditor.view)
        let module = try XCTUnwrap(module(in: coordinator))
        XCTAssertEqual(module.panels.count, 2)
        first.togglePin()
        XCTAssertEqual(module.panels.count, 1)
        XCTAssertEqual(first.panel.level, .normal)
        coordinator.settings.setEnabled(false, for: .reviewWindow)
        XCTAssertTrue(module.panels.isEmpty)
    }

    func testSwitchingWorkspaceCancelsAnInFlightReviewLoad() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        var started = false
        var cancelled = false
        coordinator.showReview(.diff(title: "Delayed", subtitle: nil) {
            started = true
            do {
                try await Task.sleep(for: .seconds(30))
                return ReviewDiffContent(sections: [])
            } catch {
                cancelled = Task.isCancelled
                throw error
            }
        }, from: coordinator.activeEditor.view)
        try await waitUntil { started }
        let url = try file("workspace.txt", "")
        coordinator.workspace.openFolder(url.deletingLastPathComponent())
        try await waitUntil { cancelled }
        XCTAssertTrue(module(in: coordinator)?.panels.isEmpty == true)
    }

    func testLastMainTabClosesReviewAndDetachesLayout() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        let storage = try XCTUnwrap(coordinator.activeEditor.textView.textStorage)
        for _ in 0..<6 {
            coordinator.reviewActiveDocument()
            let review = try await panel(in: coordinator)
            weak let layout = review.visibleEditor?.textView.layoutManager
            XCTAssertEqual(storage.layoutManagers.count, 2)
            review.dismiss(restoreFocus: false)
            try await waitUntil { layout == nil }
            XCTAssertEqual(storage.layoutManagers.count, 1)
        }
        coordinator.reviewActiveDocument()
        let review = try await panel(in: coordinator)
        coordinator.closeTab(.document(document.id), in: coordinator.editorLayout.focusedPaneID)
        XCTAssertNil(review.visibleEditor)
        XCTAssertTrue(storage.layoutManagers.isEmpty)
        XCTAssertTrue(module(in: coordinator)?.panels.isEmpty == true)
    }

    func testHistoryRebasesAfterAnEditToAnEarlierLiveTarget() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let first = try coordinator.openFileInPane(file("first.txt", "original\n"), inNewTab: true)
        let main = coordinator.activeEditor
        XCTAssertTrue(main.selectUTF16Range(NSRange(location: 0, length: 8)))
        coordinator.reviewActiveDocument()
        let review = try await panel(in: coordinator)
        let editor = try XCTUnwrap(review.visibleEditor)
        try await waitUntil { editor.selectedUTF16Range.length == 8 }
        coordinator.newDocument()
        coordinator.reviewActiveDocument()
        coordinator.documents.updateContent(id: first.id, content: "header\noriginal\n")
        review.goBack()
        try await waitUntil { editor.selectedUTF16Range == NSRange(location: 7, length: 8) }
        XCTAssertEqual(review.currentLiveDocumentID, first.id)
        review.goForward()
        XCTAssertEqual(review.currentLiveDocumentID, coordinator.documents.activeDocumentID)
    }

    func testPromoteRestoresFocusedMainPaneSelectionAndViewport() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let text = (0..<900).map { "Line \($0) let value = 2" }.joined(separator: "\n")
        let url = try file("promote.txt", text)
        let selection = (text as NSString).range(of: "Line 440")
        let top = (text as NSString).range(of: "Line 437").location
        let document = try coordinator.openFileInPane(url, inNewTab: true)
        let main = coordinator.activeEditor
        let state = viewport(at: selection.location, length: selection.length, top: top, fraction: 0.3)
        main.setViewportState(state, for: document.id)
        coordinator.reviewActiveDocument()
        let review = try await panel(in: coordinator)
        let floating = try XCTUnwrap(review.visibleEditor)
        try await waitUntil { floating.selectedUTF16Range == selection }
        coordinator.newDocument()
        review.panel.sendEvent(try key(36, flags: .command, panel: review.panel))
        XCTAssertNil(review.visibleEditor)
        XCTAssertEqual(coordinator.documents.activeDocumentID, document.id)
        try await waitUntil { main.selectedUTF16Range == selection }
        let restored = try XCTUnwrap(main.viewportState(for: document.id)?.sessionState)
        XCTAssertEqual(restored.scrollAnchor, top)
        XCTAssertEqual(restored.lineFraction, 0.3, accuracy: 0.08)
    }

    func testEscapeDefersToMarkedTextThenCloses() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        coordinator.showWindow(nil)
        let main = coordinator.activeEditor
        main.focus()
        coordinator.reviewActiveDocument()
        let review = try await panel(in: coordinator)
        review.toggleLock()
        let editor = try XCTUnwrap(review.visibleEditor)
        editor.focus()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        let escape = try key(53, panel: review.panel)
        input.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(input.hasMarkedText())
        XCTAssertFalse(review.handleKey(escape))
        input.unmarkText()
        XCTAssertTrue(review.handleKey(escape))
        XCTAssertNil(review.visibleEditor)
        XCTAssertTrue(coordinator.window?.firstResponder === main.textView)

        let owner = try XCTUnwrap(coordinator.window)
        let search = NSSearchField(frame: NSRect(x: 10, y: 10, width: 160, height: 24))
        owner.contentView?.addSubview(search)
        XCTAssertTrue(owner.makeFirstResponder(search))
        let document = try XCTUnwrap(coordinator.documents.activeDocument)
        coordinator.showReview(.source([ReviewLocation(documentID: document.id, url: document.fileURL)], selected: 0), from: search)
        let reopened = try await panel(in: coordinator)
        reopened.panel.sendEvent(try key(13, flags: .command, panel: reopened.panel))
        XCTAssertNil(reopened.visibleEditor)
        XCTAssertTrue(coordinator.window?.firstResponder === main.textView)
    }

    func testReferencesAndCallHierarchyPassEntireResultList() throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: "/tmp/references.go")
        let outline = OutlineViewController()
        _ = outline.view
        outline.canReview = { true }
        let items = (0..<8).map { index in
            let target = location(url, line: index)
            return OutlineViewController.Item("Symbol \(index)", location: DocumentLocation(uri: FileDocumentURI.encode(url), range: target.range!))
        }
        var recorded: ([ReviewLocation], Int)?
        outline.onReview = { targets, index, _ in recorded = (targets, index) }
        for mode in [OutlineViewController.Mode.references, .hierarchy] {
            outline.setItems(items, for: mode)
            outline.show(mode)
            outline.reviewItem(at: 1)
            XCTAssertEqual(recorded?.0.count, 8)
            XCTAssertEqual(recorded?.1, 1)
            XCTAssertEqual(recorded?.0[1].range?.start.line, 1)
            XCTAssertEqual(recorded?.0[1].subtitle, mode == .hierarchy ? "Symbol 1" : nil)
        }
    }

    func testPeekDefinitionCommandAndModifierClickUseLocalSymbols() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        coordinator.showWindow(nil)
        let url = try file("local.swift", "func sample() {}\nsample()\n")
        _ = try coordinator.openFileInPane(url, inNewTab: true)
        let main = coordinator.activeEditor
        let hit = (main.displayedText as NSString).range(of: "sample()", options: .backwards)
        XCTAssertTrue(main.selectUTF16Range(NSRange(location: hit.location + 1, length: 0)))
        XCTAssertTrue(coordinator.commands.execute(.peekDefinition))
        let review = try await panel(in: coordinator)
        XCTAssertEqual(review.visibleEditor?.reviewDocument?.fileURL, url)
        try await waitUntil { review.visibleEditor?.selectedUTF16Range.location == 5 }
        let reviewEditor = try XCTUnwrap(review.visibleEditor)
        XCTAssertTrue(reviewEditor.selectUTF16Range(NSRange(location: hit.location + 1, length: 0)))
        review.panel.sendEvent(try key(38, flags: [.option, .command], characters: "j", panel: review.panel))
        try await waitUntil { reviewEditor.selectedUTF16Range.location == 5 }
        review.dismiss(restoreFocus: true)

        let input = try XCTUnwrap(main.textView as? EditorTextView)
        let manager = try XCTUnwrap(input.layoutManager)
        let container = try XCTUnwrap(input.textContainer)
        manager.ensureLayout(for: container)
        let glyph = manager.glyphIndexForCharacter(at: hit.location + 1)
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let point = input.convert(NSPoint(x: rect.midX + input.textContainerOrigin.x, y: rect.midY + input.textContainerOrigin.y), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [.option, .command],
                                                     timestamp: 0, windowNumber: coordinator.window?.windowNumber ?? 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        input.mouseDown(with: click)
        let opened = try await panel(in: coordinator)
        XCTAssertFalse(review === opened)
        try await waitUntil { opened.visibleEditor?.selectedUTF16Range.location == 5 }
    }

    func testGitGutterShowsClickedHunkAndCommitReviewShowsFullDiff() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let original = (1...40).map { "old \($0)" }.joined(separator: "\n") + "\n"
        let url = try file("git-lines.txt", original)
        let root = url.deletingLastPathComponent()
        let runner = GitCommandRunner()
        _ = try await runner.run(["init", "-q"], cwd: root)
        _ = try await runner.run(["config", "user.name", "Review Fixture"], cwd: root)
        _ = try await runner.run(["config", "user.email", "review@example.invalid"], cwd: root)
        let candidate = try await GitRepository.discover(at: root, runner: runner)
        let repository = try XCTUnwrap(candidate)
        try await repository.stageAll()
        try await repository.commit(message: "Original")
        let latest = original.replacingOccurrences(of: "old 3\n", with: "new 3\n")
            .replacingOccurrences(of: "old 30\n", with: "new 30\n")
        try latest.write(to: url, atomically: true, encoding: .utf8)

        _ = try coordinator.openFileInPane(url, inNewTab: true)
        coordinator.activeEditor.onLineChangeClick?(30)
        let review = try await panel(in: coordinator, isReady: { $0.diffViewer?.changedFilePaths == ["git-lines.txt"] })
        let viewer = try XCTUnwrap(review.diffViewer)
        XCTAssertTrue(viewer.isSideBySide)
        XCTAssertFalse(coordinator.showingDiff)
        review.promoteLocation()
        try await waitUntil { coordinator.activeEditor.inlineBlameCurrentLine == 30 }

        coordinator.settings.inlineBlameEnabled = true
        _ = coordinator.activeEditor.selectUTF16Range(NSRange(location: 0, length: 0))
        try await waitUntil { coordinator.sourceControl?.canInspectInlineBlame == true }
        let sourceControl = try XCTUnwrap(coordinator.sourceControl as? SourceControlModule)
        sourceControl.reviewInlineBlame()
        let committed = try await panel(in: coordinator, isReady: { $0.diffViewer?.changedFilePaths == ["git-lines.txt"] })
        XCTAssertNotNil(committed.diffViewer)
        XCTAssertFalse(coordinator.showingDiff)
    }

    func testQuickFixPreviewAppliesToOpenBufferAndUnopenedFile() async throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let before = "let name = \"原🙂\"\n"
        let after = "let name = \"新\"\n"
        let open = try file("open.swift", before)
        let closed = try file("closed.swift", before)
        let document = try coordinator.openFileInPane(open, inNewTab: true)
        let applier = WorkspaceEditApplier(documents: coordinator.documents, editor: coordinator.activeEditor)
        let snapshot = applier.snapshot()
        let range = try XCTUnwrap(NavigationRange(utf16Range: (before as NSString).range(of: "原🙂"), in: before))
        let replacement = LSPTextEdit(range: range, newText: "新")
        let edit = try JSONDecoder().decode(LSPWorkspaceEdit.self, from: JSONEncoder().encode(["changes": [
            FileDocumentURI.encode(open): [replacement], FileDocumentURI.encode(closed): [replacement],
        ]]))
        coordinator.showReview(.diff(title: L10n.text("Preview Changes…"), subtitle: "Rename") {
            try await applier.preview(edit, to: snapshot, actionName: "Rename", isCurrent: { true }, didApply: { _ in })
        }, from: coordinator.activeEditor.view)
        let review = try await panel(in: coordinator, isReady: { $0.diffViewer?.changedFilePaths.count == 2 })
        XCTAssertEqual(coordinator.documents.document(id: document.id)?.content, before)
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), before)
        let diffView = try XCTUnwrap(review.diffViewer?.view)
        diffView.layoutSubtreeIfNeeded()
        let views = visibleDescendants(of: diffView)
        let scroll = try XCTUnwrap(views.compactMap { $0 as? NSScrollView }.first)
        XCTAssertEqual(scroll.convert(scroll.bounds, to: diffView), diffView.bounds)
        XCTAssertFalse(views.contains { $0 is NSSegmentedControl })
        let strip = try XCTUnwrap((review.panel as? ReviewPanel)?.titleStrip)
        let point = strip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), to: nil)
        let menu = try XCTUnwrap(strip.menu(for: mouseDown(.rightMouseDown, at: point, in: review.panel)))
        XCTAssertEqual(menu.item(withTitle: L10n.text("Apply Diff"))?.keyEquivalent, "\r")
        XCTAssertEqual(menu.item(withTitle: L10n.text("Jump to File"))?.keyEquivalent, "")

        review.panel.sendEvent(try key(36, flags: .command, panel: review.panel))
        try await waitUntil { self.module(in: coordinator)?.panels.isEmpty == true }
        XCTAssertEqual(coordinator.activeEditor.displayedText, after)
        XCTAssertEqual(coordinator.documents.document(id: document.id)?.revision, document.revision + 1)
        XCTAssertEqual(try String(contentsOf: open, encoding: .utf8), before)
        XCTAssertEqual(try String(contentsOf: closed, encoding: .utf8), after)
        XCTAssertFalse(coordinator.documents.documents.contains { $0.fileURL == closed })
        coordinator.activeEditor.textView.undoManager?.undo()
        XCTAssertEqual(coordinator.activeEditor.displayedText, before)
    }

    private func workspace() throws -> WindowCoordinator {
        _ = NSApplication.shared
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { defaults.removePersistentDomain(forName: key) }
        let commands = CommandRegistry(present: L10n.command, searchAliases: L10n.commandSearchAliases)
        return WindowCoordinator(commands: commands, defaults: defaults)
    }

    private func module(in coordinator: WindowCoordinator) -> ReviewWindowModule? {
        coordinator.reviewWindow as? ReviewWindowModule
    }

    private func panel(in coordinator: WindowCoordinator, isReady: @MainActor (ReviewPanelController) -> Bool = { $0.visibleEditor != nil })
        async throws -> ReviewPanelController {
        try await waitUntil { self.module(in: coordinator)?.panels.last.map(isReady) == true }
        return try XCTUnwrap(module(in: coordinator)?.panels.last)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now > limit {
                XCTFail("Timed out waiting for the review state", file: file, line: line)
                throw CocoaError(.fileReadUnknown)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func location(_ url: URL, line: Int) -> ReviewLocation {
        let position = NavigationPosition(line: line, character: 0)
        return ReviewLocation(url: url, range: NavigationRange(start: position, end: position))
    }

    private func viewport(at location: Int, length: Int = 0, top: Int, fraction: Double) -> EditorViewportState {
        EditorViewportState(session: SessionEditorViewState(selections: [NSRange(location: location, length: length)],
            affinityUpstream: false, horizontalOffset: 0, verticalOffset: 0, scrollAnchor: top,
            lineFraction: fraction, followsCaret: false))
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], characters: String = "", panel: NSPanel) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: panel.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: code))
    }

    private func mouseDown(_ type: NSEvent.EventType, at point: NSPoint, in panel: NSPanel) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func visibleDescendants(of view: NSView) -> [NSView] {
        view.subviews.filter { !$0.isHidden }.flatMap { [$0] + visibleDescendants(of: $0) }
    }
}

@MainActor
private final class DragRecordingReviewPanel: ReviewPanel {
    var dragEvent: NSEvent?

    override func performDrag(with event: NSEvent) { dragEvent = event }
}
