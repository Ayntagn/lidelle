import AppKit

@MainActor
final class EditorTextView: NSTextView {
    var definitionClick: ((Int) -> Bool)?
    var indentWithSpaces: (() -> Bool)?
    private(set) var inlayHints = InlayHintOverlay()
    private var lastDrawnCurrentLine = NSRect.zero

    override func insertTab(_ sender: Any?) {
        if indentWithSpaces?() != true { super.insertTab(sender) }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let band = currentLineBand()
        lastDrawnCurrentLine = band
        if band.intersects(rect) {
            Theme.currentLineBg.setFill()
            band.intersection(rect).fill()
        }
    }

    func invalidateCurrentLine() {
        setNeedsDisplay(lastDrawnCurrentLine)
        setNeedsDisplay(currentLineBand())
    }

    func currentLineBand() -> NSRect {
        guard isEditable, let layout = layoutManager, let container = textContainer,
              let storage = textStorage else { return .zero }
        let offset = selectedRange().location
        guard offset <= storage.length else { return .zero }

        let fragment: NSRect
        if offset == storage.length, layout.extraLineFragmentTextContainer === container {
            fragment = layout.extraLineFragmentRect
        } else if storage.length == 0 {
            fragment = NSRect(x: 0, y: 0, width: 1, height: layout.defaultLineHeight(for: Theme.editorFont))
        } else {
            let character = min(offset, storage.length - 1)
            guard character < layout.firstUnlaidCharacterIndex() else { return .zero }
            let glyph = layout.glyphIndexForCharacter(at: character)
            fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
        }
        return NSRect(x: bounds.minX, y: fragment.minY + textContainerOrigin.y,
                      width: bounds.width, height: fragment.height)
    }

    func setInlayHints(_ hints: [EditorInlayHint]) {
        inlayHints = InlayHintOverlay(hints)
        setNeedsDisplay(visibleRect)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Syntax and semantic attributes retain dynamic colors, so only the visible area needs redrawing.
        setNeedsDisplay(visibleRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        inlayHints.draw(in: dirtyRect, textView: self)
    }

    override func mouseDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, let definitionClick, let layout = layoutManager, let container = textContainer {
            let point = convert(event.locationInWindow, from: nil)
            let origin = textContainerOrigin
            let textPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
            let glyphs = layout.glyphRange(forBoundingRect: NSRect(origin: textPoint, size: NSSize(width: 1, height: 1)),
                                           in: container)
            if glyphs.length > 0 {
                let glyph = layout.glyphIndex(for: textPoint, in: container)
                if NSLocationInRange(glyph, glyphs) {
                    let glyphRect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                    if glyphRect.contains(textPoint), definitionClick(layout.characterIndexForGlyph(at: glyph)) { return }
                }
            }
        }
        super.mouseDown(with: event)
    }

    func anchorRect(atUTF16Offset offset: Int) -> NSRect? {
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage,
              (0...storage.length).contains(offset) else { return nil }
        let origin = textContainerOrigin
        if storage.length == 0 {
            return NSRect(x: origin.x, y: origin.y, width: 1, height: Theme.editorFont.pointSize)
        }
        let character = min(offset, storage.length - 1)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: character, length: 1),
                                       actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let rect: NSRect
        if offset == storage.length, layout.extraLineFragmentTextContainer === container {
            rect = layout.extraLineFragmentUsedRect
        } else {
            let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect = offset < storage.length ? bounds
                : NSRect(x: bounds.maxX, y: bounds.minY, width: 1, height: bounds.height)
        }
        return NSRect(x: rect.minX + origin.x, y: rect.minY + origin.y,
                      width: max(1, rect.width), height: max(1, rect.height))
    }
}
