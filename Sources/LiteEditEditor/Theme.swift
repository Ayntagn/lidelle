import AppKit
import LiteEditSyntax

package enum Theme {
    // Monokai-inspired palette
    package static let background       = NSColor(srgbRed: 0.153, green: 0.157, blue: 0.133, alpha: 1) // #272822
    package static let foreground       = NSColor(srgbRed: 0.973, green: 0.973, blue: 0.949, alpha: 1) // #F8F8F2
    package static let comment          = NSColor(srgbRed: 0.459, green: 0.443, blue: 0.369, alpha: 1) // #75715E
    package static let string           = NSColor(srgbRed: 0.902, green: 0.859, blue: 0.455, alpha: 1) // #E6DB74
    package static let keyword          = NSColor(srgbRed: 0.976, green: 0.149, blue: 0.447, alpha: 1) // #F92672
    package static let function         = NSColor(srgbRed: 0.651, green: 0.886, blue: 0.182, alpha: 1) // #A6E22E
    package static let number           = NSColor(srgbRed: 0.682, green: 0.506, blue: 1.000, alpha: 1) // #AE81FF
    package static let type             = NSColor(srgbRed: 0.400, green: 0.851, blue: 0.937, alpha: 1) // #66D9EF
    static let member                   = NSColor(srgbRed: 0.824, green: 0.890, blue: 0.953, alpha: 1)
    static let syntaxAccent             = NSColor(srgbRed: 0.992, green: 0.592, blue: 0.122, alpha: 1)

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

    package static let selection        = NSColor(srgbRed: 0.286, green: 0.282, blue: 0.235, alpha: 1)
    package static let cursor           = NSColor(srgbRed: 0.973, green: 0.973, blue: 0.949, alpha: 1)

    package static let gutterBg         = NSColor(srgbRed: 0.184, green: 0.184, blue: 0.165, alpha: 1)
    package static let gutterText       = NSColor(srgbRed: 0.565, green: 0.565, blue: 0.541, alpha: 1)
    package static let gutterActiveText = NSColor(srgbRed: 0.800, green: 0.800, blue: 0.780, alpha: 1)

    package static let sidebarBg        = NSColor(srgbRed: 0.141, green: 0.145, blue: 0.122, alpha: 1)
    package static let sidebarText      = NSColor(srgbRed: 0.800, green: 0.800, blue: 0.780, alpha: 1)

    package static let tabBarBg         = NSColor(srgbRed: 0.130, green: 0.133, blue: 0.114, alpha: 1)
    package static let tabActive        = background // seamless with editor
    package static let tabInactive      = NSColor(srgbRed: 0.130, green: 0.133, blue: 0.114, alpha: 1)
    package static let tabText          = NSColor(srgbRed: 0.550, green: 0.545, blue: 0.520, alpha: 1)
    package static let tabTextActive    = NSColor(srgbRed: 0.973, green: 0.973, blue: 0.949, alpha: 1)
    package static let border           = NSColor(srgbRed: 0.180, green: 0.184, blue: 0.161, alpha: 1)

    package static let statusBg         = NSColor(srgbRed: 0.110, green: 0.114, blue: 0.098, alpha: 1)
    package static let statusText       = NSColor(srgbRed: 0.565, green: 0.565, blue: 0.541, alpha: 1)
    package static let accent           = NSColor(srgbRed: 0.976, green: 0.149, blue: 0.447, alpha: 1)

    package static let findBarBg        = NSColor(srgbRed: 0.180, green: 0.184, blue: 0.161, alpha: 1)

    package static let editorFont       = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    package static let lineNumFont      = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    package static let uiFont           = NSFont.systemFont(ofSize: 12, weight: .regular)
    package static let uiFontSmall      = NSFont.systemFont(ofSize: 11, weight: .regular)
}
