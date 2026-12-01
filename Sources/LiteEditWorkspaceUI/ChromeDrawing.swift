import AppKit

@MainActor
package enum ChromeDrawing {
    private static let tail = paragraphStyle(.byTruncatingTail)
    private static let middle = paragraphStyle(.byTruncatingMiddle)

    package static func textWidth(_ title: String, font: NSFont) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: font]).width)
    }

    package static func drawText(_ title: String, font: NSFont, color: NSColor = .secondaryLabelColor,
                         in rect: NSRect, middleTruncation: Bool = false) {
        guard !rect.isEmpty else { return }
        let height = ceil(font.ascender - font.descender + font.leading)
        let line = NSRect(x: rect.minX, y: floor(rect.midY - height / 2), width: rect.width, height: height)
        // Match the foreground contrast of AppKit's text cells on the strip backgrounds.
        let resolved = color.usingColorSpace(.sRGB) ?? color
        let transparency = 1 - resolved.alphaComponent
        let foreground = resolved.withAlphaComponent(1 - transparency * transparency)
        (title as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                 attributes: [.font: font, .foregroundColor: foreground,
                                              .paragraphStyle: middleTruncation ? middle : tail])
    }

    static func drawIcon(_ badge: WorkspaceIconBadge, size: CGFloat, in rect: NSRect) {
        guard !rect.isEmpty, let image = badge.image(size: size), image.size.width > 0, image.size.height > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = min(1, rect.width / image.size.width, rect.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let destination = NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
        // Tint the template mask so filled symbols keep their transparent inner marks.
        context.saveGState()
        context.beginTransparencyLayer(in: destination, auxiliaryInfo: nil)
        image.draw(in: destination)
        badge.color.setFill()
        destination.fill(using: .sourceIn)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    package static func drawHighlight(in rect: NSRect, pressed: Bool = false) {
        NSColor.labelColor.withAlphaComponent(pressed ? 0.15 : 0.08).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
    }

    package static func drawFocus(in rect: NSRect) {
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
        ring.lineWidth = 2
        ring.stroke()
    }

    package static func drawActivePill(in rect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
    }

    private static func paragraphStyle(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        return style
    }
}

/// A control painted by its parent. The frame follows the parent's window and scroll position.
@MainActor
package final class ChromeAccessibilityElement: NSAccessibilityElement {
    weak var host: NSView?
    package var frameInHost = NSRect.zero
    package var press: (() -> Bool)?
    var showMenu: (() -> Bool)?
    package var hasFocus: (() -> Bool)?
    package var takeFocus: (() -> Void)?

    package init(role: NSAccessibility.Role, host: NSView) {
        self.host = host
        super.init()
        setAccessibilityRole(role)
        setAccessibilityElement(true)
    }

    package override func accessibilityParent() -> Any? { host }

    package override func accessibilityFrame() -> NSRect {
        guard let host, let window = host.window, !frameInHost.isEmpty else { return .zero }
        return window.convertToScreen(host.convert(frameInHost, to: nil))
    }

    package override func accessibilityPerformPress() -> Bool { press?() ?? false }
    package override func accessibilityPerformShowMenu() -> Bool { showMenu?() ?? false }
    package override func isAccessibilityFocused() -> Bool { hasFocus?() ?? false }

    package override func setAccessibilityFocused(_ focused: Bool) {
        if focused { takeFocus?() }
    }
}
