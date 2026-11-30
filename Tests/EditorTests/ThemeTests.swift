import AppKit
import LiteEditEditor
import XCTest

final class ThemeTests: XCTestCase {
    @MainActor
    func testEditorPaletteAdaptsWithReadableContrast() async throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let colors = [Theme.foreground, Theme.keyword, Theme.string, Theme.comment,
                      Theme.number, Theme.type, Theme.function]
        func resolved(_ color: NSColor, in appearance: NSAppearance) throws -> NSColor {
            var result: NSColor?
            appearance.performAsCurrentDrawingAppearance { result = color.usingColorSpace(.sRGB) }
            return try XCTUnwrap(result)
        }
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ component: CGFloat) -> CGFloat {
                component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }

        let lightCanvas = try resolved(Theme.background, in: light)
        let darkCanvas = try resolved(Theme.background, in: dark)
        XCTAssertGreaterThan(luminance(lightCanvas), 0.95)
        XCTAssertLessThan(luminance(darkCanvas), 0.05)
        XCTAssertEqual(lightCanvas.alphaComponent, 1)
        XCTAssertEqual(darkCanvas.alphaComponent, 1)
        for color in colors {
            let lightInk = try resolved(color, in: light)
            let darkInk = try resolved(color, in: dark)
            XCTAssertNotEqual(lightInk, darkInk)
            XCTAssertGreaterThanOrEqual((luminance(lightCanvas) + 0.05) / (luminance(lightInk) + 0.05), 4.5)
            XCTAssertGreaterThanOrEqual((luminance(darkInk) + 0.05) / (luminance(darkCanvas) + 0.05), 4.5)
        }
    }
}
