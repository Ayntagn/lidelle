import AppKit

@MainActor
final class EditorTextView: NSTextView {
    var definitionClick: ((Int) -> Bool)?
    private(set) var inlayHints = InlayHintOverlay()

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
