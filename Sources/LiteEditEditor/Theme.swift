import AppKit
import LiteEditCore
import LiteEditSyntax
import struct LiteEditCore.RGBColor

package enum Theme {
    package static let background = defaultColor("editor.background")
    package static let foreground = defaultColor("editor.foreground")
    package static let gutterBg = defaultColor("editor.gutterBackground")
    package static let gutterText = defaultColor("editor.gutterForeground")
    package static let gutterActiveText = defaultColor("editor.gutterActiveForeground")
    package static let currentLineBg = defaultColor("editor.currentLine")
    package static let selection = defaultColor("editor.selection")
    package static let cursor = defaultColor("editor.cursor")
    package static let previewCodeBackground = dynamic(0xF0F2F5, 0x282B30)

    package static let comment = defaultColor("syntax.comment")
    package static let string = defaultColor("syntax.string")
    package static let keyword = defaultColor("syntax.keyword")
    package static let function = defaultColor("syntax.function")
    package static let number = defaultColor("syntax.number")
    package static let type = defaultColor("syntax.type")
    static let member = defaultColor("syntax.member")
    static let syntaxAccent = defaultColor("syntax.accent")

    package static func color(for role: SyntaxTokenRole) -> NSColor {
        switch role {
        case .plain, .variable, .punctuation: return foreground
        case .keyword, .operatorToken: return keyword
        case .string: return string
        case .comment: return comment
        case .number, .boolean, .constant: return number
        case .type: return type
        case .function: return function
        case .escape, .attribute: return syntaxAccent
        case .property, .parameter: return member
        }
    }

    package static let sidebarBg = NSColor.windowBackgroundColor
    package static let sidebarText = NSColor.labelColor
    package static let tabBarBg = defaultColor("chrome.tabBar")
    package static let tabActiveBg = defaultColor("chrome.tabActive")
    package static let tabText = NSColor.secondaryLabelColor
    package static let tabTextActive = NSColor.labelColor
    package static let border = NSColor.separatorColor
    package static let statusBg = NSColor.underPageBackgroundColor
    package static let statusText = NSColor.secondaryLabelColor
    package static let accent = NSColor.controlAccentColor
    package static let findBarBg = NSColor.controlBackgroundColor

    @MainActor package static var editorFontSize: CGFloat = 13 {
        didSet {
            guard editorFontSize != oldValue else { return }
            editorFont = NSFont.monospacedSystemFont(ofSize: editorFontSize, weight: .regular)
            lineNumFont = NSFont.monospacedSystemFont(ofSize: max(9, editorFontSize - 2), weight: .regular)
            editorSpaceAdvance = spaceAdvance(for: editorFont)
            editorLineHeight = lineHeight(for: editorFont)
        }
    }
    @MainActor package private(set) static var editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    @MainActor package private(set) static var lineNumFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    @MainActor static private(set) var editorSpaceAdvance = spaceAdvance(for: editorFont)
    @MainActor static private(set) var editorLineHeight = lineHeight(for: editorFont)

    private static func spaceAdvance(for font: NSFont) -> CGFloat {
        " ".size(withAttributes: [.font: font]).width
    }

    private static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }
    package static let uiTitleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    package static let uiFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    package static let uiFontSmall = NSFont.systemFont(ofSize: 11, weight: .regular)

    package static let gitAdded = dynamic(0x26764B, 0x68AF82)
    static let gitModified = dynamic(0x2874A7, 0x6CAFE2)
    package static let gitDeleted = dynamic(0xB53C4D, 0xE68088)
    static let overviewFind = dynamic(0x8E6400, 0xF1CB65)
    static let bracketColors = [
        dynamic(0x7A5800, 0xE7C66D), dynamic(0x28658A, 0x85BCF0),
        dynamic(0x8A387D, 0xDFA0D8), dynamic(0x2B704B, 0x83CAA2),
        dynamic(0xA44E25, 0xF0A683),
    ]

    private static let defaultLight = ThemeCatalog.builtIns.first { $0.id == "xcode-light" }!
    private static let defaultDark = ThemeCatalog.builtIns.first { $0.id == "xcode-dark" }!

    private static func defaultColor(_ role: String) -> NSColor {
        let light = RGBColor(hex: defaultLight.colors[role]!)!.nsColor
        let dark = RGBColor(hex: defaultDark.colors[role]!)!.nsColor
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    package static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
}

package enum EditorZoom: String, CaseIterable {
    case inwards = "zoomIn", outwards = "zoomOut", actualSize

    package init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers, flags) {
        case ("=", .command), ("+", .command), ("=", [.command, .shift]), ("+", [.command, .shift]): self = .inwards
        case ("-", .command), ("−", .command): self = .outwards
        case ("0", .command): self = .actualSize
        default: return nil
        }
    }

    package var command: CommandID { CommandID(rawValue) }

    @MainActor package func apply(to settings: ModuleSettingsStore) {
        switch self {
        case .inwards: settings.zoomIn()
        case .outwards: settings.zoomOut()
        case .actualSize: settings.resetZoom()
        }
    }
}

package extension AppAppearanceMode {
    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}
