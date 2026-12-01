import AppKit
import LiteEditCore
import LiteEditPluginAPI
import XCTest
@testable import LiteEditApp
@testable import LiteEditEditor

final class InlinePredictionSettingsTests: XCTestCase {
    @MainActor
    func testSettingsAndPalettePersistAndApplyInlinePredictionToggle() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let commands = CommandRegistry(present: L10n.command)
        let coordinator = WindowCoordinator(commands: commands, defaults: defaults)
        defer { coordinator.window?.close() }
        let document = coordinator.documents.newDocument()
        let text = "var notifyCount = 1\nvar _ = n"
        XCTAssertTrue(coordinator.documents.updateContent(id: document.id, content: text, baseRevision: document.revision))
        coordinator.documents.setLanguage(.go, for: document.id)
        let editor = coordinator.activeEditor
        editor.restoreViewportBeforePresentation()
        let input = try XCTUnwrap(editor.textView as? EditorTextView)
        input.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        let automatic = NSRange(location: NSNotFound, length: 0)

        XCTAssertTrue(coordinator.settings.inlinePredictionEnabled)
        input.insertText("o", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "tifyCount")
        coordinator.showSettings()
        let settings = try XCTUnwrap(coordinator.settingsWindow)
        defer { settings.window?.close() }
        let checkbox = try XCTUnwrap(predictionCheckbox(in: settings.window?.contentView))
        XCTAssertEqual(checkbox.state, .on)
        checkbox.performClick(nil)
        XCTAssertFalse(coordinator.settings.inlinePredictionEnabled)
        XCTAssertEqual(defaults.object(forKey: "LiteEdit.InlinePredictionEnabled") as? Bool, false)
        XCTAssertNil(input.inlinePrediction)
        input.insertText("t", replacementRange: automatic)
        XCTAssertNil(input.inlinePrediction)

        let command = CommandID("editor.toggle.inlinePrediction")
        XCTAssertTrue(commands.searchCommands(query: L10n.text("Inline Code Prediction")).map(\.id).contains(command))
        XCTAssertTrue(commands.execute(command))
        XCTAssertTrue(ModuleSettingsStore(defaults: defaults).inlinePredictionEnabled)
        XCTAssertEqual(checkbox.state, .on)
        input.insertText("i", replacementRange: automatic)
        XCTAssertEqual(input.inlinePrediction?.text, "fyCount")
    }

    @MainActor
    private func predictionCheckbox(in view: NSView?) -> NSButton? {
        if let button = view as? NSButton, button.title == L10n.text("Inline Code Prediction") { return button }
        return view?.subviews.lazy.compactMap { self.predictionCheckbox(in: $0) }.first
    }
}
