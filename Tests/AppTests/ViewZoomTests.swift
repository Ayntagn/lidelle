import AppKit
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
@testable import LiteEditEditor
import XCTest

@MainActor
final class ViewZoomTests: XCTestCase {
    func testMainZoomPreservesSeparateSplitAnchorsAndSharedSyntaxColors() throws {
        let coordinator = try workspace()
        defer { coordinator.settings.resetZoom(); coordinator.window?.close() }
        let window = try XCTUnwrap(coordinator.window)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("zoom.swift")
        let line = "let answer = 42\n"
        try String(repeating: line, count: 160).write(to: file, atomically: true, encoding: .utf8)
        let document = try coordinator.openFileInPane(file, inNewTab: true)
        let left = coordinator.activeEditor
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let right = coordinator.activeEditor
        window.contentView?.layoutSubtreeIfNeeded()
        left.restoreViewportBeforePresentation()
        right.restoreViewportBeforePresentation()
        let storage = try XCTUnwrap(left.textView.textStorage)
        XCTAssertTrue(storage === right.textView.textStorage)
        let keyword = try XCTUnwrap(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(keyword, coordinator.themeManager.palette(for: left.view.effectiveAppearance).color(for: .keyword))
        let start = line.utf16.count
        let editors = [left, right]
        for (index, editor) in editors.enumerated() {
            let anchor = start * (28 + index * 38)
            let selection = NSRange(location: anchor + 4, length: 6)
            let state = SessionEditorViewState(selections: [selection], affinityUpstream: false, horizontalOffset: 0,
                verticalOffset: 0, scrollAnchor: anchor, lineFraction: 0.25, followsCaret: false)
            editor.setViewportState(EditorViewportState(session: state), for: document.id)
            editor.restoreViewportBeforePresentation()
        }
        let saved = try editors.map { try XCTUnwrap($0.viewportState(for: document.id)?.sessionState) }
        let width = try XCTUnwrap(left.lineNumbers).requestedWidth
        let startHeight = try XCTUnwrap(left.textView.defaultParagraphStyle).minimumLineHeight

        NSApp.sendEvent(try key("=", code: 24, in: window))
        XCTAssertEqual(coordinator.settings.editorFontSize, 14)
        for (index, editor) in editors.enumerated() {
            let state = try XCTUnwrap(editor.viewportState(for: document.id)?.sessionState)
            XCTAssertEqual(state.scrollAnchor, saved[index].scrollAnchor)
            XCTAssertEqual(state.selections, saved[index].selections)
            XCTAssertEqual(state.lineFraction, saved[index].lineFraction, accuracy: 0.08)
            XCTAssertGreaterThan(try XCTUnwrap(editor.lineNumbers).requestedWidth, width)
            XCTAssertEqual((editor.textView.typingAttributes[.font] as? NSFont)?.pointSize, 14)
            XCTAssertGreaterThan(try XCTUnwrap(editor.textView.defaultParagraphStyle).minimumLineHeight, startHeight)
        }
        XCTAssertEqual((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, keyword)
        XCTAssertFalse(try XCTUnwrap(coordinator.documents.document(id: document.id)).isModified)

        XCTAssertTrue(coordinator.handleViewZoomKey(try key("=", code: 24, flags: [.shift, .command], in: window)))
        XCTAssertTrue(coordinator.handleViewZoomKey(try key("+", code: 69, flags: [.numericPad, .command], in: window)))
        XCTAssertEqual(coordinator.settings.editorFontSize, 16)
        XCTAssertTrue(coordinator.handleViewZoomKey(try key("−", code: 27, in: window)))
        XCTAssertEqual(coordinator.settings.editorFontSize, 15)
        XCTAssertTrue(coordinator.handleViewZoomKey(try key("0", code: 82, flags: [.numericPad, .command], in: window)))
        XCTAssertEqual(coordinator.settings.editorFontSize, 13)
    }

    func testOptionEscapeRequestsCompletionOnlyWithEditorFocus() throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        let window = try XCTUnwrap(coordinator.window)
        var completions = 0
        coordinator.commands.register(.init(id: .completeCode, title: "Completion")) { completions += 1 }
        coordinator.activeEditor.focus()
        let event = try key("\u{1B}", code: 53, flags: .option, in: window)
        NSApp.sendEvent(event)
        XCTAssertEqual(completions, 1)
        coordinator.showFind()
        NSApp.sendEvent(event)
        XCTAssertEqual(completions, 1)
    }

    func testFindOptionsExposeAccessibleToggleActionsWithoutButtonViews() throws {
        let coordinator = try workspace()
        defer { coordinator.window?.close() }
        coordinator.showFind()
        let find = try XCTUnwrap(coordinator.findBar)
        let all = descendants(of: find)
        XCTAssertFalse(all.contains { $0 is NSButton })
        let options = all.flatMap { $0.accessibilityChildren()?.compactMap { $0 as? ChromeAccessibilityElement } ?? [] }
        let regex = try XCTUnwrap(options.first { $0.accessibilityLabel() == L10n.text("Regular Expression") })
        XCTAssertTrue(regex.accessibilityPerformPress())
        XCTAssertTrue(find.usesRegularExpression)
        XCTAssertEqual(regex.accessibilityValue() as? Int, 1)
        regex.setAccessibilityFocused(true)
        XCTAssertTrue(regex.isAccessibilityFocused())
        NSApp.sendEvent(try key(" ", code: 49, flags: [], in: XCTUnwrap(coordinator.window)))
        XCTAssertFalse(find.usesRegularExpression)
    }

    private func descendants(of root: NSView) -> [NSView] {
        root.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func workspace() throws -> WindowCoordinator {
        _ = NSApplication.shared
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        addTeardownBlock { defaults.removePersistentDomain(forName: key) }
        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, pluginDescriptors: { _ in [] })
        let window = try XCTUnwrap(coordinator.window)
        window.setFrameAutosaveName("")
        window.setContentSize(NSSize(width: 1100, height: 720))
        window.makeKeyAndOrderFront(nil)
        return coordinator
    }

    private func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = .command,
                     in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}
