import AppKit
import LiteEditCore

@MainActor
final class EditorTextView: NSTextView {
    var definitionClick: ((Int) -> Bool)?
    var peekDefinitionClick: ((Int) -> Bool)?
    var onInsertIndent: (() -> Bool)?
    var onAcceptInlinePrediction: ((Bool) -> Bool)?
    var onDismissInlinePrediction: (() -> Bool)?
    private var inlinePredictionLine = NSRect.zero
    var inlinePrediction: InlinePrediction? {
        didSet {
            guard inlinePrediction != oldValue else { return }
            let old = inlinePredictionLine
            inlinePredictionLine = inlinePrediction == nil ? .zero : currentLineBand().intersection(visibleRect)
            if !old.isEmpty { setNeedsDisplay(old) }
            if !inlinePredictionLine.isEmpty, inlinePredictionLine != old { setNeedsDisplay(inlinePredictionLine) }
        }
    }
    var onMultiInsert: ((String) -> Bool)?
    var onBeginComposition: (() -> Void)?
    var onSelectColumn: ((NSPoint, NSPoint) -> Void)?
    weak var foldState: PaneFoldState?
    var onUnfold: ((Int) -> Void)?
    var secondaryCarets: [NSRange] = [] {
        didSet {
            guard secondaryCarets != oldValue else { return }
            for rect in drawnSecondaryCarets.values { invalidateDecoration(rect) }
            drawnSecondaryCarets.removeAll(keepingCapacity: true)
            for range in secondaryCarets {
                if let rect = secondaryCaretRect(at: range.location) { invalidateDecoration(rect) }
            }
        }
    }
    private var drawnSecondaryCarets: [NSRange: NSRect] = [:]
    private var columnAnchor: NSPoint?
    private var foldPills: [Int: NSRect] = [:]
    private var guideSelectionColumn = 0
    private var whitespaceSelections: [NSRange] = []
    var whitespace = EditorViewportWhitespace() {
        didSet { if whitespace != oldValue { setNeedsDisplay(visibleRect) } }
    }
    var onFocus: (() -> Void)?
    var onResignFocus: (() -> Void)?
    var documentUndoManager: (() -> UndoManager?)?
    var onCompositionChange: (() -> Void)?
    var onBreakUndoCoalescing: (() -> Void)?
    var onTypeCharacter: ((String) -> Void)?
    var onCancelLanguageHelp: (() -> Bool)?
    var onDismissHover: (() -> Bool)?
    var onHoverOffset: ((Int?) -> Void)? {
        didSet { if (oldValue == nil) != (onHoverOffset == nil) { updateTrackingAreas() } }
    }
    var presentedPassiveHoverRange: NSRange?
    private var symbolHoverTracking: NSTrackingArea?
    private var lastHoverScreenPoint: NSPoint?
    var inlineBlame: InlineBlameDecoration? {
        didSet {
            guard inlineBlame != oldValue else { return }
            invalidateDecoration(drawnInlineBlame)
            drawnInlineBlame = .zero
            if let rect = inlineBlameDrawing()?.rect { invalidateDecoration(rect) }
        }
    }
    private var drawnInlineBlame = NSRect.zero
    var onInlineBlameClick: (() -> Void)?
    var inlineBlameMenu: (() -> NSMenu?)?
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
        guard isEditable else { return }
        _ = onDismissHover?()
        let commitsComposition = isComposing
        let previousRange = selectedRange()
        if !commitsComposition, replacementRange.location == NSNotFound,
           let text = (string as? String) ?? (string as? NSAttributedString)?.string,
           onMultiInsert?(text) == true { return }
        if commitsComposition { compositionDepth += 1 }
        if let text = string as? String, let first = text.first {
            isTypingInsertion = !commitsComposition && text.count == 1 && !first.isNewline && first != "\t"
        }
        preserveTypingMetrics()
        super.insertText(string, replacementRange: replacementRange)
        preserveTypingMetrics()
        let typedCharacter = isTypingInsertion && selectedRange() != previousRange ? string as? String : nil
        isTypingInsertion = false
        if commitsComposition {
            compositionDepth -= 1
            onCompositionChange?()
        }
        if let typedCharacter { onTypeCharacter?(typedCharacter) }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard isEditable else { return }
        _ = onDismissHover?()
        if !isComposing { onBeginComposition?() }
        compositionDepth += 1
        onBreakUndoCoalescing?()
        onCompositionChange?()
        preserveTypingMetrics()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionDepth -= 1
        onCompositionChange?()
    }

    override func unmarkText() {
        compositionDepth += 1
        super.unmarkText()
        compositionDepth -= 1
        preserveTypingMetrics()
        onCompositionChange?()
    }

    func preserveTypingMetrics() {
        guard let paragraph = defaultParagraphStyle else { return }
        var attributes = typingAttributes
        guard (attributes[.font] as? NSFont) != Theme.editorFont ||
            (attributes[.paragraphStyle] as? NSParagraphStyle) != paragraph else { return }
        attributes[.font] = Theme.editorFont
        attributes[.paragraphStyle] = paragraph
        typingAttributes = attributes
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, !isComposing, onDismissInlinePrediction?() == true { return }
        if !isComposing, inlinePrediction != nil {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if event.keyCode == 124, modifiers == .option, onAcceptInlinePrediction?(true) == true { return }
        }
        if event.keyCode == 53, !isComposing, onCancelLanguageHelp?() == true { return }
        let dismissedHover = onDismissHover?() == true
        if event.keyCode == 53, !isComposing, dismissedHover { return }
        if event.modifierFlags.contains(.command) || event.characters?.unicodeScalars.allSatisfy({
            CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value)
        }) != false {
            onBreakUndoCoalescing?()
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        onBreakUndoCoalescing?()
        if !isComposing, let text = NSPasteboard.general.string(forType: .string),
           onMultiInsert?(text) == true { return }
        super.paste(sender)
        onBreakUndoCoalescing?()
    }

    @objc func undo(_ sender: Any?) {
        guard isEditable else { return }
        if isComposing { unmarkText() }
        documentUndoManager?()?.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard isEditable else { return }
        if isComposing { unmarkText() }
        documentUndoManager?()?.redo()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return isEditable && documentUndoManager?()?.canUndo == true
        case #selector(redo(_:)): return isEditable && documentUndoManager?()?.canRedo == true
        default: return super.validateUserInterfaceItem(item)
        }
    }
    private(set) var inlayHints = InlayHintOverlay()
    private var lastDrawnCurrentLine = NSRect.zero
    var themePalette: ThemePalette?
    var activeBrackets: [NSRange] = [] {
        didSet {
            guard activeBrackets != oldValue else { return }
            for rect in drawnBracketRects.values { invalidateDecoration(rect) }
            drawnBracketRects.removeAll(keepingCapacity: true)
            for range in activeBrackets {
                if let rect = bracketOutlineRect(at: range.location) { invalidateDecoration(rect.insetBy(dx: -1, dy: -1)) }
            }
        }
    }
    private var drawnBracketRects: [NSRange: NSRect] = [:]

    override func insertTab(_ sender: Any?) {
        if !isComposing, inlinePrediction != nil, onAcceptInlinePrediction?(false) == true { return }
        if onInsertIndent?() != true { super.insertTab(sender) }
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
        let band = currentLineBand()
        guard band != lastDrawnCurrentLine else { return }
        invalidateDecoration(lastDrawnCurrentLine)
        invalidateDecoration(band)
    }

    func currentLineBand() -> NSRect {
        guard isEditable, let fragment = laidOutLineFragment(at: selectedRange().location) else { return .zero }
        return NSRect(x: bounds.minX, y: fragment.minY, width: bounds.width, height: fragment.height)
    }

    func laidOutLineFragment(at offset: Int) -> NSRect? {
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage,
              (0...storage.length).contains(offset) else { return nil }
        let fragment: NSRect
        if offset == storage.length, layout.extraLineFragmentTextContainer === container {
            fragment = layout.extraLineFragmentRect
        } else if storage.length == 0 {
            fragment = NSRect(x: 0, y: 0, width: 1, height: layout.defaultLineHeight(for: Theme.editorFont))
        } else {
            let character = min(offset, storage.length - 1)
            guard hasViewportLayout(at: character) else { return nil }
            let glyph = layout.glyphIndexForCharacter(at: character)
            fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
        }
        return fragment.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    private func invalidateDecoration(_ rect: NSRect) {
        let damage = rect.intersection(visibleRect)
        if !damage.isEmpty { setNeedsDisplay(damage) }
    }

    private func bracketOutlineRect(at offset: Int) -> NSRect? {
        anchorRect(atUTF16Offset: offset, requiringViewportLayout: true)?.insetBy(dx: -0.5, dy: 1)
    }

    private func secondaryCaretRect(at offset: Int) -> NSRect? {
        guard let rect = anchorRect(atUTF16Offset: offset, requiringViewportLayout: true) else { return nil }
        return NSRect(x: rect.minX.rounded(), y: rect.minY, width: 1, height: rect.height)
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
        let dirtyRect = dirtyRect.intersection(bounds)
        guard !dirtyRect.isEmpty else { return }
        // AppKit can skip drawBackground(in:) when drawing into a transparent clip view.
        if !drawsBackground { drawCurrentLine(in: dirtyRect) }
        super.draw(dirtyRect)
        drawWhitespaceAndFolds(in: dirtyRect)
        let dirtyCharacters = dirtyCharacterRange(in: dirtyRect)
        if let dirtyCharacters { drawSecondaryCarets(in: dirtyRect, characters: dirtyCharacters) }
        inlayHints.draw(in: dirtyRect, textView: self, palette: themePalette)
        if let blame = inlineBlameDrawing(), blame.rect.intersects(dirtyRect) {
            drawnInlineBlame = blame.rect
            blame.text.draw(with: blame.rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        if let prediction = inlinePredictionDrawing(), prediction.rect.intersects(dirtyRect) {
            inlinePredictionLine = prediction.rect.insetBy(dx: -1, dy: -1).intersection(visibleRect)
            NSGraphicsContext.saveGraphicsState()
            prediction.rect.intersection(dirtyRect).clip()
            prediction.text.draw(at: prediction.rect.origin)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let characters = dirtyCharacters, !activeBrackets.isEmpty {
            (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.7).setStroke()
            for range in activeBrackets where NSIntersectionRange(characters, range).length > 0 {
                guard let rect = bracketOutlineRect(at: range.location) else { continue }
                drawnBracketRects[range] = rect.insetBy(dx: -1, dy: -1)
                let outline = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
                outline.lineWidth = 1
                outline.stroke()
            }
        }
    }

    func inlineBlameDrawing() -> (rect: NSRect, text: NSAttributedString)? {
        inlineBlame?.drawing(in: self)
    }

    func inlinePredictionDrawing() -> (rect: NSRect, text: NSAttributedString)? {
        inlinePrediction.flatMap { InlinePredictionDecoration.drawing($0, in: self) }
    }

    override func mouseDown(with event: NSEvent) {
        _ = onDismissHover?()
        onBreakUndoCoalescing?()
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let point = convert(event.locationInWindow, from: nil)
        if modifiers.isEmpty, inlineBlameDrawing()?.rect.contains(point) == true, let onInlineBlameClick {
            onInlineBlameClick()
            return
        }
        if let line = foldPills.first(where: { $0.value.contains(point) })?.key,
           foldState?.isCollapsed(line: line) == true {
            onUnfold?(line)
            return
        }
        if modifiers == .option, isEditable, !isComposing {
            window?.makeFirstResponder(self)
            let origin = textContainerOrigin
            let anchor = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
            columnAnchor = anchor
            onSelectColumn?(anchor, anchor)
            return
        }
        let click = modifiers == [.option, .command] ? peekDefinitionClick : (modifiers == .command ? definitionClick : nil)
        if !isComposing, let click, let layout = layoutManager, let container = textContainer {
            let origin = textContainerOrigin
            let textPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
            let rect = NSRect(origin: textPoint, size: NSSize(width: 1, height: 1))
            let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
            if glyphs.length > 0 {
                let glyph = layout.glyphIndex(for: textPoint, in: container)
                if NSLocationInRange(glyph, glyphs) {
                    let glyphRect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                    if glyphRect.contains(textPoint), click(layout.characterIndexForGlyph(at: glyph)) { return }
                }
            }
        }
        super.mouseDown(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if onHoverOffset != nil, symbolHoverTracking == nil {
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(area)
            symbolHoverTracking = area
            lastHoverScreenPoint = NSEvent.mouseLocation
        } else if onHoverOffset == nil, let area = symbolHoverTracking {
            removeTrackingArea(area)
            symbolHoverTracking = nil
            lastHoverScreenPoint = nil
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if let onHoverOffset, let window {
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let previous = lastHoverScreenPoint
            lastHoverScreenPoint = point
            let moved = previous.map { abs($0.x - point.x) > 0.25 || abs($0.y - point.y) > 0.25 } ?? true
            if moved || event.deltaX != 0 || event.deltaY != 0 {
                onHoverOffset(hoveredCharacter(for: event))
            }
        }
        super.mouseMoved(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        // AppKit sends entry when a newly key or resized window covers the
        // stationary pointer. Only movement starts a new symbol dwell.
        if onHoverOffset != nil, let window {
            lastHoverScreenPoint = window.convertPoint(toScreen: event.locationInWindow)
            if let range = presentedPassiveHoverRange, let offset = hoveredCharacter(for: event),
               NSLocationInRange(offset, range) {
                onHoverOffset?(offset)
            }
        }
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverOffset?(nil)
        super.mouseExited(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        _ = onDismissHover?()
        super.scrollWheel(with: event)
    }

    private func hoveredCharacter(for event: NSEvent) -> Int? {
        guard !isComposing, let layout = layoutManager, let container = textContainer else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let textPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let probe = NSRect(origin: textPoint, size: NSSize(width: 1, height: 1))
        let available = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: probe, in: container)
        guard visibleRect.contains(point), available.length > 0 else { return nil }
        let glyph = layout.glyphIndex(for: textPoint, in: container)
        guard NSLocationInRange(glyph, available),
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(textPoint) else {
            return nil
        }
        return layout.characterIndexForGlyph(at: glyph)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if inlineBlameDrawing()?.rect.contains(point) == true, let menu = inlineBlameMenu?() { return menu }
        return super.menu(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = columnAnchor else { super.mouseDragged(with: event); return }
        autoscroll(with: event)
        let origin = textContainerOrigin
        let point = convert(event.locationInWindow, from: nil)
        onSelectColumn?(anchor, NSPoint(x: point.x - origin.x, y: point.y - origin.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard columnAnchor != nil else { super.mouseUp(with: event); return }
        columnAnchor = nil
    }

    func invalidateWhitespaceSelection() {
        var changed = false
        if whitespace.showsGuides, let storage = textStorage, selectedRange().location <= storage.length {
            let text = storage.string as NSString
            let line = text.lineRange(for: NSRange(location: selectedRange().location, length: 0))
            let column = min(256, whitespace.indentation(in: text, line: line)) / whitespace.indentWidth
            changed = column != guideSelectionColumn
            guideSelectionColumn = column
        }
        if whitespace.mode == .selection {
            let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
            changed = changed || ranges != whitespaceSelections
            whitespaceSelections = ranges
        }
        if changed { setNeedsDisplay(visibleRect) }
    }

    private func dirtyCharacterRange(in dirtyRect: NSRect) -> NSRange? {
        guard !secondaryCarets.isEmpty || !activeBrackets.isEmpty,
              let layout = layoutManager, let container = textContainer else { return nil }
        let origin = textContainerOrigin
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y),
                                                       in: container)
        guard glyphs.length > 0 else { return nil }
        return layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    private func drawSecondaryCarets(in dirtyRect: NSRect, characters: NSRange) {
        guard !secondaryCarets.isEmpty else { return }
        (themePalette?.cursor ?? Theme.cursor).setFill()
        for caret in secondaryCarets where NSLocationInRange(caret.location, characters) ||
            caret.location == textStorage?.length && caret.location == NSMaxRange(characters) {
            guard let rect = secondaryCaretRect(at: caret.location),
                  rect.intersects(dirtyRect) else { continue }
            drawnSecondaryCarets[caret] = rect
            rect.fill()
        }
    }

    private static let spaceAdvance = " ".size(withAttributes: [.font: Theme.editorFont]).width

    func drawWhitespaceAndFolds(in dirtyRect: NSRect) {
        let folds = foldState?.hasHiddenText == true
        guard folds || whitespace.showsGuides || whitespace.mode != .off,
              let layout = layoutManager, let container = textContainer,
              let text = textStorage?.string as NSString?, text.length > 0 else {
            foldPills.removeAll(keepingCapacity: true)
            return
        }
        let origin = textContainerOrigin
        let rect = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        guard glyphs.length > 0 else { return }
        if !foldPills.isEmpty {
            foldPills = foldPills.filter { visibleRect.intersects($0.value) && !$0.value.intersects(dirtyRect) }
        }
        let foreground = themePalette?.gutterText ?? Theme.gutterText
        let guides = NSBezierPath()
        let activeGuides = NSBezierPath()
        let marks = whitespace.mode == .off ? nil : NSBezierPath()
        let activeLine = text.lineRange(for: selectedRange())
        let activeIndent = whitespace.showsGuides ? whitespace.indentation(in: text, line: activeLine) : 0
        var selections = IndexSet()
        if whitespace.mode == .selection {
            for selection in selectedRanges.map(\.rangeValue) {
                selections.insert(integersIn: selection.location..<NSMaxRange(selection))
            }
        }
        var renderedMarks = 0
        let backingScale = window?.backingScaleFactor ?? 2
        let guidesOnly = !folds && marks == nil
        let width = whitespace.indentWidth
        let left = origin.x + container.lineFragmentPadding
        func appendGuides(at start: Int, in fragment: NSRect) {
            let indent = whitespace.indentation(in: text, line: NSRange(location: start, length: text.length - start))
            guard indent >= width else { return }
            let active = min(activeIndent, indent) / width * width
            for column in stride(from: width, through: min(indent, 256), by: width) {
                let rawX = left + (CGFloat(column) - 0.5) * Self.spaceAdvance
                guard dirtyRect.minX <= rawX, rawX <= dirtyRect.maxX else { continue }
                let x = (rawX * backingScale).rounded() / backingScale + 0.5 / backingScale
                let path = column == active ? activeGuides : guides
                path.move(to: NSPoint(x: x, y: fragment.minY + origin.y))
                path.line(to: NSPoint(x: x, y: fragment.maxY + origin.y))
            }
        }
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, used, _, glyphRange, _ in
            guard glyphRange.length > 0, fragment.height > 0 else { return }
            if guidesOnly {
                let start = layout.characterIndexForGlyph(at: glyphRange.location)
                // Wrapped continuation fragments do not start at a physical line break.
                if start == 0 {
                    appendGuides(at: start, in: fragment)
                } else {
                    switch text.character(at: start - 1) {
                    case 10, 13, 0x2028, 0x2029: appendGuides(at: start, in: fragment)
                    default: break
                    }
                }
                return
            }
            var range = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            guard range.length > 0,
                  self.foldState?.touchesHidden(NSRange(location: range.location, length: 0)) != true else { return }
            let line = text.lineRange(for: NSRange(location: range.location, length: 0))
            range = NSIntersectionRange(range, line)
            guard range.length > 0 else { return }
            if self.whitespace.showsGuides, range.location == line.location {
                appendGuides(at: line.location, in: fragment)
            }
            if let marks, renderedMarks < 512 {
                self.whitespace.marks(in: text, fragment: range, line: line, selections: selections) { offset, unit in
                    guard renderedMarks < 512 else { return }
                    let index = layout.glyphIndexForCharacter(at: offset)
                    guard NSLocationInRange(index, glyphRange) else { return }
                    let point = layout.location(forGlyphAt: index)
                    let x = fragment.minX + point.x + origin.x
                    let y = fragment.midY + origin.y
                    guard dirtyRect.minX - Self.spaceAdvance <= x, x <= dirtyRect.maxX else { return }
                    switch unit {
                    case 32:
                        marks.appendOval(in: NSRect(x: x + Self.spaceAdvance / 2 - 0.7,
                                                     y: y - 0.7, width: 1.4, height: 1.4))
                    case 9:
                        marks.move(to: NSPoint(x: x + 1, y: y))
                        marks.line(to: NSPoint(x: x + 6, y: y))
                        marks.line(to: NSPoint(x: x + 4, y: y - 2))
                        marks.move(to: NSPoint(x: x + 6, y: y))
                        marks.line(to: NSPoint(x: x + 4, y: y + 2))
                    default:
                        marks.move(to: NSPoint(x: x + 5, y: y - 3))
                        marks.line(to: NSPoint(x: x + 5, y: y + 1))
                        marks.line(to: NSPoint(x: x + 1, y: y + 1))
                        marks.line(to: NSPoint(x: x + 3, y: y + 3))
                    }
                    renderedMarks += 1
                }
            }
            if folds, NSMaxRange(range) == NSMaxRange(line),
               let header = self.foldState?.collapsedHeader(atBodyStart: NSMaxRange(line)) {
                let x = origin.x + min(used.maxX + 4, fragment.maxX - 20)
                let pill = NSRect(x: x, y: origin.y + fragment.midY - 6, width: 16, height: 12)
                self.foldPills[header] = pill
                foreground.withAlphaComponent(0.15).setFill()
                NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
                ("…" as NSString).draw(at: NSPoint(x: x + 4, y: pill.minY - 2), withAttributes: [
                    .font: Theme.lineNumFont, .foregroundColor: foreground,
                ])
            }
        }
        func stroke(_ path: NSBezierPath, alpha: CGFloat) {
            guard !path.isEmpty else { return }
            foreground.withAlphaComponent(alpha).setStroke()
            path.lineWidth = 1 / backingScale
            path.stroke()
        }
        stroke(guides, alpha: 0.21)
        stroke(activeGuides, alpha: 0.43)
        if let marks { stroke(marks, alpha: 0.55) }
    }

    func hasViewportLayout(at character: Int) -> Bool {
        guard let layout = layoutManager, let container = textContainer else { return false }
        if !layout.hasNonContiguousLayout { return character < layout.firstUnlaidCharacterIndex() }
        let origin = textContainerOrigin
        let viewport = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: viewport, in: container)
        return glyphs.length > 0 &&
            NSLocationInRange(character, layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
    }

    func anchorRect(atUTF16Offset offset: Int, requiringViewportLayout: Bool = false) -> NSRect? {
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage,
              (0...storage.length).contains(offset) else { return nil }
        let origin = textContainerOrigin
        if storage.length == 0 {
            return NSRect(x: origin.x, y: origin.y, width: 1, height: Theme.editorFont.pointSize)
        }
        let character = min(offset, storage.length - 1)
        let atEnd = offset == storage.length
        if atEnd, !requiringViewportLayout {
            layout.ensureLayout(forCharacterRange: NSRange(location: character, length: 1))
        }
        let rect: NSRect
        if atEnd, layout.extraLineFragmentTextContainer === container {
            rect = layout.extraLineFragmentUsedRect
        } else {
            guard !requiringViewportLayout || hasViewportLayout(at: character) else { return nil }
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: character, length: 1),
                                           actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect = atEnd ? NSRect(x: bounds.maxX, y: bounds.minY, width: 1, height: bounds.height) : bounds
        }
        return NSRect(x: rect.minX + origin.x, y: rect.minY + origin.y,
                      width: max(1, rect.width), height: max(1, rect.height))
    }
}
