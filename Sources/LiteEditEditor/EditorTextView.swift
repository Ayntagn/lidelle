import AppKit

@MainActor
final class EditorTextView: NSTextView {
    var definitionClick: ((Int) -> Bool)?
    var indentWithSpaces: (() -> Bool)?
    var onFocus: (() -> Void)?
    var onResignFocus: (() -> Void)?
    var documentUndoManager: (() -> UndoManager?)?
    var onCompositionChange: (() -> Void)?
    var onBreakUndoCoalescing: (() -> Void)?
    private var compositionDepth = 0
    private(set) var isTypingInsertion = false

    var isComposing: Bool { compositionDepth > 0 || hasMarkedText() }

    override var undoManager: UndoManager? { documentUndoManager?() ?? super.undoManager }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onResignFocus?() }
        return accepted
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let commitsComposition = isComposing
        if commitsComposition { compositionDepth += 1 }
        if let text = string as? String, let first = text.first {
            isTypingInsertion = !commitsComposition && text.count == 1 && !first.isNewline && first != "\t"
        }
        super.insertText(string, replacementRange: replacementRange)
        isTypingInsertion = false
        if commitsComposition {
            compositionDepth -= 1
            onCompositionChange?()
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        compositionDepth += 1
        onBreakUndoCoalescing?()
        onCompositionChange?()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionDepth -= 1
        onCompositionChange?()
    }

    override func unmarkText() {
        compositionDepth += 1
        super.unmarkText()
        compositionDepth -= 1
        onCompositionChange?()
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.characters?.unicodeScalars.allSatisfy({
            CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value)
        }) != false {
            onBreakUndoCoalescing?()
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        onBreakUndoCoalescing?()
        super.paste(sender)
        onBreakUndoCoalescing?()
    }

    @objc func undo(_ sender: Any?) {
        if isComposing { unmarkText() }
        documentUndoManager?()?.undo()
    }

    @objc func redo(_ sender: Any?) {
        if isComposing { unmarkText() }
        documentUndoManager?()?.redo()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return documentUndoManager?()?.canUndo == true
        case #selector(redo(_:)): return documentUndoManager?()?.canRedo == true
        default: return super.validateUserInterfaceItem(item)
        }
    }
    private(set) var inlayHints = InlayHintOverlay()
    private var lastDrawnCurrentLine = NSRect.zero
    var themePalette: ThemePalette?
    var activeBrackets: [NSRange] = [] {
        didSet { setNeedsDisplay(visibleRect) }
    }

    override func insertTab(_ sender: Any?) {
        if indentWithSpaces?() != true { super.insertTab(sender) }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if drawsBackground { drawCurrentLine(in: rect) }
    }

    private func drawCurrentLine(in rect: NSRect) {
        let band = currentLineBand()
        lastDrawnCurrentLine = band
        if band.intersects(rect) {
            (themePalette?.currentLine ?? Theme.currentLineBg).setFill()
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
        setNeedsDisplay(visibleRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        // AppKit can skip drawBackground(in:) when drawing into a transparent clip view.
        if !drawsBackground { drawCurrentLine(in: dirtyRect) }
        super.draw(dirtyRect)
        inlayHints.draw(in: dirtyRect, textView: self, palette: themePalette)
        if let layout = layoutManager, let container = textContainer, !activeBrackets.isEmpty {
            let origin = textContainerOrigin
            let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y),
                                          in: container)
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.7).setStroke()
            for range in activeBrackets where NSIntersectionRange(characters, range).length > 0 {
                guard let rect = anchorRect(atUTF16Offset: range.location) else { continue }
                let outline = NSBezierPath(roundedRect: rect.insetBy(dx: -0.5, dy: 1), xRadius: 2, yRadius: 2)
                outline.lineWidth = 1
                outline.stroke()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        onBreakUndoCoalescing?()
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
