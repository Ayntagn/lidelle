import AppKit
import LiteEditCore
import LiteEditSyntax

package enum Theme {
    package static let background = dynamic(0xFFFFFF, 0x1E1F22)
    package static let foreground = dynamic(0x1D1D1F, 0xE6E8EC)
    package static let gutterBg = dynamic(0xF7F7F8, 0x1B1C1F)
    package static let gutterText = dynamic(0x686B73, 0x9AA1AF)
    package static let gutterActiveText = foreground
    package static let selection = dynamic(0xEDF4FF, 0x344760)
    package static let cursor = foreground
    static let previewCodeBackground = dynamic(0xF0F2F5, 0x282B30)

    package static let comment = dynamic(0x58685F, 0x9AA5B5)
    package static let string = dynamic(0x9E263D, 0xF7A394)
    package static let keyword = dynamic(0x90226F, 0xF4A0CA)
    package static let function = dynamic(0x214DAB, 0x92D7C7)
    package static let number = dynamic(0x4D3CA0, 0xC9B7FA)
    package static let type = dynamic(0x006768, 0x83CDEB)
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
    package static let tabBarBg = NSColor.windowBackgroundColor
    package static let tabInactive = NSColor.windowBackgroundColor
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
