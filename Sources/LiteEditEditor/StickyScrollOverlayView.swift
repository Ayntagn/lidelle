import AppKit
import LiteEditSyntax

final class StickyScrollOverlayView: NSView {
    var headers: [StickyScopeHeader] = [] { didSet { needsDisplay = true } }
    var palette: ThemePalette? { didSet { needsDisplay = true } }
    var gutterWidth: CGFloat = 48 { didSet { needsDisplay = true } }
    var rowHeight: CGFloat = 17 { didSet { if rowHeight != oldValue { needsDisplay = true } } }
    var onJump: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        // AppKit can invalidate beyond the bounds of this overlay.
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        rect.clip()
        defer { NSGraphicsContext.restoreGraphicsState() }

        (palette?.background ?? Theme.background).withAlphaComponent(1).setFill()
        rect.fill()
        let gutter = min(max(0, gutterWidth), bounds.width)
        let gutterRight = bounds.minX + gutter
        (palette?.gutterBackground ?? Theme.gutterBg).withAlphaComponent(1).setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: gutter, height: bounds.height).fill()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Theme.editorFont, .foregroundColor: palette?.foreground ?? Theme.foreground, .paragraphStyle: style,
        ]
        let numberAttributes: [NSAttributedString.Key: Any] = [
            .font: Theme.lineNumFont, .foregroundColor: palette?.gutterText ?? Theme.gutterText,
        ]
        for (index, header) in headers.enumerated() {
            let y = bounds.minY + CGFloat(index) * rowHeight
            let number = "\(header.line)" as NSString
            let size = number.size(withAttributes: numberAttributes)
            number.draw(at: NSPoint(x: gutterRight - size.width - 10, y: y + (rowHeight - size.height) / 2),
                        withAttributes: numberAttributes)
            (header.text as NSString).draw(
                in: NSRect(x: gutterRight + 13, y: y, width: max(0, bounds.maxX - gutterRight - 18), height: rowHeight),
                withAttributes: attrs)
        }
        Theme.border.setFill()
        let pixel = min(bounds.height, 1 / (window?.backingScaleFactor ?? 1))
        NSRect(x: bounds.minX, y: bounds.maxY - pixel, width: bounds.width, height: pixel).fill()
    }

    override func mouseDown(with event: NSEvent) {
        let row = Int((convert(event.locationInWindow, from: nil).y - bounds.minY) / rowHeight)
        if headers.indices.contains(row) { onJump?(headers[row].utf16Offset) }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
