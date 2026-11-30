import Foundation
import XCTest
@testable import LiteEditCore

final class ThemeCatalogTests: XCTestCase {
    func testBuiltInsHaveDistinctIDsAndReadableForeground() throws {
        let themes = ThemeCatalog.builtIns
        XCTAssertEqual(themes.count, 12)
        XCTAssertEqual(Set(themes.map(\.id)).count, 12)
        for theme in themes {
            let foreground = try XCTUnwrap(theme.colors["editor.foreground"].flatMap(RGBColor.init(hex:)))
            let background = try XCTUnwrap(theme.colors["editor.background"].flatMap(RGBColor.init(hex:)))
            XCTAssertGreaterThanOrEqual(foreground.contrastRatio(with: background), 4.5, theme.id)
        }
    }

    func testBuiltInBasesPassTheCompleteImportContrastValidation() throws {
        let (folder, catalog) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.json")
        for theme in ThemeCatalog.builtIns {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 1, "id": theme.id + "-copy", "name": theme.name,
                "appearance": theme.appearance.rawValue, "base": theme.id, "colors": [:],
            ])
            try data.write(to: source)
            XCTAssertNoThrow(try catalog.importTheme(from: source), theme.id)
        }
    }

    func testImportInheritsRolesAndReloadKeepsLastValidCopy() throws {
        let (folder, catalog) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.json")
        try Data(##"{"version":1,"id":"my-theme","name":"My Theme","appearance":"dark","base":"xcode-dark","colors":{"syntax.comment":"#B1D992"}}"##.utf8).write(to: source)
        let theme = try catalog.importTheme(from: source)
        XCTAssertEqual(theme.colors["syntax.comment"], "#B1D992")
        XCTAssertEqual(theme.colors["editor.background"], "#1F2024")
        XCTAssertFalse(theme.isBuiltIn)
        let restored = ThemeCatalog(directoryURL: catalog.directoryURL)
        XCTAssertTrue(restored.reload().isEmpty)
        XCTAssertEqual(restored.theme(id: "my-theme"), theme)
        let installed = catalog.directoryURL.appendingPathComponent("my-theme.json")
        try Data("broken".utf8).write(to: installed)
        XCTAssertEqual(restored.reload().count, 1)
        XCTAssertEqual(restored.theme(id: "my-theme"), theme)
    }

    func testRejectsInvalidImportsWithoutLeavingInstalledFiles() throws {
        let (folder, catalog) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.json")
        let cases: [(String, String)] = [
            ("{", "JSON"),
            (String(repeating: " ", count: 32_769), "32 KiB"),
            (##"{"version":2,"id":"custom","name":"Custom","appearance":"light","colors":{}}"##, "version"),
            (##"{"version":1,"id":"xcode-light","name":"Duplicate","appearance":"light","colors":{}}"##, "built-in"),
            (##"{"version":1,"id":"custom","name":"Custom","appearance":"light","colors":{"editor.foreground":"#GG0000"}}"##, "hex"),
            (##"{"version":1,"id":"custom","name":"Custom","appearance":"light","colors":{"editor.foreground":"#EEEEEE"}}"##, "contrast"),
            (##"{"version":1,"id":"../custom","name":"Custom","appearance":"light","colors":{}}"##, "ID"),
        ]
        for (json, fragment) in cases {
            try Data(json.utf8).write(to: source)
            XCTAssertThrowsError(try catalog.importTheme(from: source)) { error in
                XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains(fragment), "\(error)")
                XCTAssertTrue(error.localizedDescription.contains("source.json"))
            }
        }
        XCTAssertEqual(catalog.themes.count, 12)
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalog.directoryURL.path))
    }

    func testStrictHexAndWCAGContrast() throws {
        let black = try XCTUnwrap(RGBColor(hex: "#000000"))
        let white = try XCTUnwrap(RGBColor(hex: "#FFFFFF"))
        XCTAssertEqual(white.contrastRatio(with: black), 21, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(RGBColor(hex: "#12345680")).alpha, 128.0 / 255, accuracy: 0.0001)
        for invalid in ["FFFFFF", "#123", "#FFFFFFFF ", "#FFFFFF\n", "#+12345", "#😀00000"] {
            XCTAssertNil(RGBColor(hex: invalid), invalid)
        }
    }

    func testScrimAlsoProtectsBackdropColorsBetweenBlackAndWhite() throws {
        let gray = try XCTUnwrap(RGBColor(hex: "#757575"))
        let black = try XCTUnwrap(RGBColor(hex: "#000000"))
        let white = try XCTUnwrap(RGBColor(hex: "#FFFFFF"))
        XCTAssertGreaterThan(gray.contrastRatio(with: black), 4.5)
        XCTAssertGreaterThan(gray.contrastRatio(with: white), 4.5)
        let floor = try XCTUnwrap(RGBColor.scrimFloor(background: white, foregrounds: [gray]))
        XCTAssertGreaterThan(floor, 0.98)
        let scrim = RGBColor(red: 1, green: 1, blue: 1, alpha: floor)
        XCTAssertGreaterThanOrEqual(gray.contrastRatio(with: scrim.composited(over: black)), 4.5)
        XCTAssertNil(RGBColor.scrimFloor(background: gray, foregrounds: [gray]))
    }

    @MainActor
    func testGlassAndThemeSettingsPersistWithClampedOpacity() {
        let name = "ThemeCatalogTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleSettingsStore(defaults: defaults)
        XCTAssertEqual(store.glassSurfaceMode, .chromeGlass)
        XCTAssertEqual(store.editorBackdropOpacity, 0.92)
        XCTAssertEqual(store.lightThemeID, "xcode-light")
        XCTAssertEqual(store.darkThemeID, "xcode-dark")
        store.glassSurfaceMode = .translucentGlass
        store.editorBackdropOpacity = 0.1
        store.lightThemeID = "catppuccin-latte"
        store.darkThemeID = "one-dark"
        let restored = ModuleSettingsStore(defaults: defaults)
        XCTAssertEqual(restored.glassSurfaceMode, .translucentGlass)
        XCTAssertEqual(restored.editorBackdropOpacity, 0.60)
        XCTAssertEqual(restored.lightThemeID, "catppuccin-latte")
        XCTAssertEqual(restored.darkThemeID, "one-dark")
        restored.editorBackdropOpacity = 2
        XCTAssertEqual(store.editorBackdropOpacity, 1)
    }

    private func fixture() throws -> (URL, ThemeCatalog) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, ThemeCatalog(directoryURL: folder.appendingPathComponent("themes", isDirectory: true)))
    }
}
