import AppKit
import LiteEditSyntax

final class StickyScrollOverlayView: NSView {
    var headers: [StickyScopeHeader] = [] { didSet { needsDisplay = true } }
    var palette: ThemePalette? { didSet { needsDisplay = true } }
    var gutterWidth: CGFloat = 48 { didSet { needsDisplay = true } }
    var rowHeight: CGFloat = 17
    var onJump: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        (palette?.background ?? Theme.background).setFill()
        dirtyRect.fill()
        (palette?.gutterBackground ?? Theme.gutterBg).setFill()
        NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height).fill()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Theme.editorFont, .foregroundColor: palette?.foreground ?? Theme.foreground, .paragraphStyle: style,
        ]
        let gutter: [NSAttributedString.Key: Any] = [
            .font: Theme.lineNumFont, .foregroundColor: palette?.gutterText ?? Theme.gutterText,
        ]
        for (index, header) in headers.enumerated() {
            let y = CGFloat(index) * rowHeight
            let number = "\(header.line)" as NSString
            let size = number.size(withAttributes: gutter)
            number.draw(at: NSPoint(x: gutterWidth - size.width - 10, y: y + (rowHeight - size.height) / 2),
                        withAttributes: gutter)
            (header.text as NSString).draw(
                in: NSRect(x: gutterWidth + 13, y: y, width: max(0, bounds.width - gutterWidth - 18), height: rowHeight),
                withAttributes: attrs)
        }
        Theme.border.setFill()
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        NSRect(x: 0, y: bounds.height - pixel, width: bounds.width, height: pixel).fill()
    }

    override func mouseDown(with event: NSEvent) {
        let row = Int(convert(event.locationInWindow, from: nil).y / rowHeight)
        if headers.indices.contains(row) { onJump?(headers[row].utf16Offset) }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
