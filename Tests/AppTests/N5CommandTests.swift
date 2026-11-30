@testable import LiteEditWorkspaceUI
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
@testable import LiteEditApp
import XCTest

final class N5CommandTests: XCTestCase {
    @MainActor
    func testEditingCommandsHaveLocalizedTitlesAndNoncollidingBindings() {
        let english = L10n.Catalog(mode: .english)
        let chinese = L10n.Catalog(mode: .simplifiedChinese)
        XCTAssertEqual(english.keys, chinese.keys)
        let commands = EditorShortcuts.editingMenuActions.map(\.descriptor)
        XCTAssertEqual(commands.filter { $0.title.contains("Fold") || $0.title.hasPrefix("Unfold") }.count, 4)
        for command in commands {
            XCTAssertTrue(english.keys.contains(command.title), command.title)
            XCTAssertNotEqual(chinese.text(command.title), english.text(command.title))
        }
        XCTAssertEqual(commands.first(where: { $0.title == "Skip Current & Add Next Occurrence" })?.shortcutDisplay, "⌘K ⌘D")
        XCTAssertEqual(commands.first(where: { $0.title == "Expand Selection" })?.shortcutDisplay, "⌃⇧→")
        XCTAssertEqual(commands.first(where: { $0.title == "Shrink Selection" })?.shortcutDisplay, "⌃⇧←")
        XCTAssertTrue(L10n.languageCommandAliases(.go).contains("将语言设为 Go"))
    }

    func testQuickOpenParsesOptionalOneBasedLineAndColumn() {
        let line = QuickOpenPanel.fileQuery("Sources/file.swift:28")
        XCTAssertEqual(line.name, "Sources/file.swift")
        XCTAssertEqual(line.position, TextPosition(line: 27, utf16Column: 0))
        let column = QuickOpenPanel.fileQuery("file.swift:28:5")
        XCTAssertEqual(column.name, "file.swift")
        XCTAssertEqual(column.position, TextPosition(line: 27, utf16Column: 4))
        XCTAssertNil(QuickOpenPanel.fileQuery("notes:0").position)
    }
}
