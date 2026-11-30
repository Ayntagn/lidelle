import AppKit
import LiteEditCore
import LiteEditSyntax

package enum Theme {
    package static let background = dynamic(0xFFFFFF, 0x1F2024)
    package static let foreground = dynamic(0x1D1D1F, 0xE6E8EC)
    package static let gutterBg = background
    package static let gutterText = dynamic(0x686B73, 0x636976)
    package static let gutterActiveText = dynamic(0x343D49, 0xC8CCD4)
    package static let currentLineBg = dynamic(0xF6F8FC, 0x292B32)
    package static let selection = dynamic(0xEDF4FF, 0x344760)
    package static let cursor = foreground
    static let previewCodeBackground = dynamic(0xF0F2F5, 0x282B30)

    package static let comment = dynamic(0x536579, 0x73A742)
    package static let string = dynamic(0xC41A16, 0xFC6A5D)
    package static let keyword = dynamic(0x9B2393, 0xFC5FA3)
    package static let function = dynamic(0x326D74, 0x67B7A4)
    package static let number = dynamic(0x1C00CF, 0xD0BF69)
    package static let type = dynamic(0x0B4F79, 0x5DD8FF)
    static let member = dynamic(0x42596B, 0xBDD7E8)
    static let syntaxAccent = dynamic(0x875011, 0xF0CA8E)

    static func color(for role: SyntaxTokenRole) -> NSColor {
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
    package static let tabBarBg = dynamic(0xF1F2F5, 0x23252A)
    package static let tabActiveBg = dynamic(0xFCFCFD, 0x2D3037)
    package static let tabText = NSColor.secondaryLabelColor
    package static let tabTextActive = NSColor.labelColor
    package static let border = NSColor.separatorColor
    package static let statusBg = NSColor.underPageBackgroundColor
    package static let statusText = NSColor.secondaryLabelColor
    package static let accent = NSColor.controlAccentColor
    package static let findBarBg = NSColor.controlBackgroundColor

    package static let editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    package static let lineNumFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    package static let uiTitleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    package static let uiFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    package static let uiFontSmall = NSFont.systemFont(ofSize: 11, weight: .regular)

    package static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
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
