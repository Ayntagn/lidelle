import AppKit
import LiteEditCore
import LiteEditSyntax
import XCTest
@testable import LiteEditEditor
import struct LiteEditCore.RGBColor

final class ThemeContrastTests: TemporaryDirectoryTestCase {
    @MainActor
    func testScrimKeepsCanvasInkReadableAtBackdropExtremes() async throws {
        let settings = try makeSettings()
        settings.glassSurfaceMode = .translucentGlass
        settings.editorBackdropOpacity = 0.60
        var increaseContrast = false
        let manager = ThemeManager(settings: settings, catalog: ThemeCatalog(directoryURL: directory),
                                   reduceTransparency: { false }, increaseContrast: { increaseContrast })
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            let palette = manager.palette(for: appearance)
            let opacity = manager.effectiveScrimOpacity(for: appearance)
            XCTAssertGreaterThan(opacity, 0.60)
            XCTAssertLessThanOrEqual(opacity, 1)
            let tint = try rgb(palette.background, alpha: opacity)
            let inks = try [palette.foreground, palette.gutterText, palette.gutterActiveText,
                            palette.color(for: .keyword), palette.color(for: .string),
                            palette.color(for: .comment)].map { try rgb($0) }
            let markers = try [palette.cursor, palette.diagnosticColor(for: .error),
                               palette.diagnosticColor(for: .warning)].map { try rgb($0) }
            for backdrop in ["#000000", "#FFFFFF"] {
                let composite = tint.composited(over: try XCTUnwrap(RGBColor(hex: backdrop)))
                for ink in inks { XCTAssertGreaterThanOrEqual(ink.contrastRatio(with: composite), 4.5) }
                for marker in markers { XCTAssertGreaterThanOrEqual(marker.contrastRatio(with: composite), 3) }
            }
            let selection = try rgb(palette.selection)
            let currentLine = try rgb(palette.currentLine)
            XCTAssertEqual(selection.alpha, 1)
            XCTAssertEqual(currentLine.alpha, 1)
            XCTAssertGreaterThanOrEqual(inks[0].contrastRatio(with: selection), 4.5)
            for ink in [inks[0]] + Array(inks.dropFirst(3)) {
                XCTAssertGreaterThanOrEqual(ink.contrastRatio(with: currentLine), 4.5)
            }

            increaseContrast = true
            manager.refresh()
            XCTAssertGreaterThanOrEqual(manager.effectiveScrimOpacity(for: appearance), max(0.95, opacity))
            increaseContrast = false
            manager.refresh()
        }
    }

    @MainActor
    func testReduceTransparencyRestoresOpaqueScrollTextAndGutter() async throws {
        let settings = try makeSettings()
        settings.glassSurfaceMode = .translucentGlass
        var reduceTransparency = false
        let manager = ThemeManager(settings: settings, catalog: ThemeCatalog(directoryURL: directory),
                                   reduceTransparency: { reduceTransparency }, increaseContrast: { false })
        let events = EventBus()
        let editor = EditorViewController(documents: DocumentStore(events: events), events: events,
                                          themeManager: manager)
        let gutter = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? LineNumberView }.first)
        XCTAssertFalse(editor.textView.drawsBackground)
        XCTAssertFalse(editor.scrollView.drawsBackground)
        XCTAssertFalse(gutter.drawsBackground)

        reduceTransparency = true
        manager.refresh()
        XCTAssertEqual(manager.effectiveScrimOpacity(for: editor.view.effectiveAppearance), 1)
        XCTAssertTrue(editor.textView.drawsBackground)
        XCTAssertTrue(editor.scrollView.drawsBackground)
        XCTAssertTrue(gutter.drawsBackground)
    }

    @MainActor
    func testLiveThemeChangeRepaintsSharedStorageWithExistingTreeSitterSnapshot() async throws {
        let settings = try makeSettings()
        let manager = ThemeManager(settings: settings, catalog: ThemeCatalog(directoryURL: directory))
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let presentations = EditorPresentationRegistry(documents: documents, events: events)
        let file = directory.appendingPathComponent("sample.go")
        try "package sample\nvar value = `begin\nreturn 42\nend`\n".write(to: file, atomically: true, encoding: .utf8)
        let document = try documents.openFile(url: file, inNewTab: true)
        let editors = (0..<2).map { _ in
            EditorViewController(documents: documents, events: events, presentations: presentations,
                                 themeManager: manager)
        }
        for editor in editors { editor.view.appearance = NSAppearance(named: .darkAqua) }
        let first = editors[0]
        let storage = try XCTUnwrap(first.textView.textStorage)
        let presentation = try XCTUnwrap(first.documentPresentation)
        let fullRange = NSRange(location: 0, length: storage.length)
        let rawString = (storage.string as NSString).range(of: "return 42")
        let number = (storage.string as NSString).range(of: "42")
        func ink(at index: Int) -> NSColor? {
            storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
        }
        let oldPalette = manager.palette(for: first.view.effectiveAppearance)
        let deadline = ContinuousClock.now + .seconds(3)
        while ink(at: rawString.location) != oldPalette.color(for: .string), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ink(at: rawString.location), oldPalette.color(for: .string))
        first.setSemanticTokens([SemanticTokenSpan(range: number, role: .type)],
                                for: document.id, revision: document.revision, language: .go)

        settings.darkThemeID = "tokyo-night"

        let newPalette = manager.palette(for: first.view.effectiveAppearance)
        XCTAssertNotEqual(newPalette.color(for: .string), oldPalette.color(for: .string))
        XCTAssertEqual(ink(at: rawString.location), newPalette.color(for: .string))
        XCTAssertEqual(ink(at: number.location), newPalette.color(for: .type))
        for editor in editors {
            XCTAssertTrue(editor.textView.textStorage === storage)
            XCTAssertEqual(editor.textView.backgroundColor, newPalette.background)
        }
        let batch = presentation.syntax.highlights(for: document, in: fullRange)
        guard case .treeSitter = batch.stage else { return XCTFail("Theme change invalidated the parsed snapshot") }
        XCTAssertEqual(documents.document(id: document.id)?.revision, document.revision)
    }

    @MainActor
    private func makeSettings() throws -> ModuleSettingsStore {
        let suite = "LiteEdit.ThemeContrastTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return ModuleSettingsStore(defaults: defaults)
    }

    private func rgb(_ color: NSColor, alpha: Double? = nil) throws -> RGBColor {
        let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
        return RGBColor(red: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent,
                        alpha: alpha ?? srgb.alphaComponent)
    }
}
