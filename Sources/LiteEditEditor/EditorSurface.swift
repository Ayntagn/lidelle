import AppKit
import LiteEditCore

package struct EditorViewportState {
    var selections: [NSRange] = [NSRange(location: 0, length: 0)]
    var affinity: NSSelectionAffinity = .downstream
    var scrollOrigin: NSPoint = .zero
    var scrollAnchor: Int?
    var lineFraction: CGFloat = 0
    var followsCaret = true

    package var caretOffset: Int {
        get { selections.first?.location ?? 0 }
        set { selections = [NSRange(location: newValue, length: 0)] }
    }

    package init(caretOffset: Int = 0) {
        self.caretOffset = caretOffset
    }

    package init(session: SessionEditorViewState) {
        selections = session.selections
        affinity = session.affinityUpstream ? .upstream : .downstream
        scrollOrigin = NSPoint(x: session.horizontalOffset, y: session.verticalOffset)
        scrollAnchor = session.scrollAnchor
        lineFraction = session.lineFraction
        followsCaret = session.followsCaret
    }

    package var sessionState: SessionEditorViewState {
        SessionEditorViewState(selections: selections, affinityUpstream: affinity == .upstream,
                               horizontalOffset: scrollOrigin.x, verticalOffset: scrollOrigin.y,
                               scrollAnchor: scrollAnchor, lineFraction: lineFraction, followsCaret: followsCaret)
    }

    @MainActor
    package init(textView: NSTextView, scrollView: NSScrollView) {
        selections = textView.selectedRanges.map(\.rangeValue)
        affinity = textView.selectionAffinity
        scrollOrigin = scrollView.contentView.bounds.origin
        followsCaret = false
        guard scrollOrigin.y > 0, let layout = textView.layoutManager, let container = textView.textContainer else {
            return
        }
        let origin = textView.textContainerOrigin
        if layout.allowsNonContiguousLayout {
            // A viewport captured between a scroll and its next draw can
            // still contain estimated line heights. Capture its text anchor
            // only after those rows have real geometry.
            let rect = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
            layout.ensureLayout(forBoundingRect: rect, in: container)
            scrollOrigin = scrollView.contentView.bounds.origin
        }
        let rect = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        guard glyphs.length > 0 else { return }
        var lineGlyphs = NSRange()
        let line = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &lineGlyphs,
                                           withoutAdditionalLayout: true)
        guard line.height > 0, lineGlyphs.length > 0 else { return }
        scrollAnchor = layout.characterIndexForGlyph(at: lineGlyphs.location)
        lineFraction = (rect.minY - line.minY) / line.height
    }

    package mutating func rebase(through edits: [EditorTextEdit], in text: NSString) {
        selections = selections.map { range in
            let start = EditorTextEdit.translate(range.location, pastInsertions: true, through: edits)
            let end = EditorTextEdit.translate(NSMaxRange(range), pastInsertions: range.length == 0, through: edits)
            return Self.clamp(NSRange(location: start, length: max(0, end - start)), in: text)
        }
        if let scrollAnchor {
            let translated = EditorTextEdit.translate(scrollAnchor, pastInsertions: true, through: edits)
            self.scrollAnchor = TextCoordinateMap.clampToCharacterBoundary(translated, in: text)
        }
    }

    @MainActor
    package func restore(textView: NSTextView, scrollView: NSScrollView, restoreSelection: Bool = true,
                         prepareAnchor: (Int) -> Void = { _ in }) {
        var target = scrollOrigin
        if let layout = textView.layoutManager, let container = textView.textContainer {
            if let scrollAnchor, let length = textView.textStorage?.length, length > 0 {
                let character = min(scrollAnchor, length - 1)
                prepareAnchor(character)
                layout.ensureLayout(forCharacterRange: NSRange(location: character, length: 1))
                let glyph = layout.glyphIndexForCharacter(at: character)
                let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                target.y = line.minY + textView.textContainerOrigin.y + line.height * lineFraction
            }
            if target != .zero {
                let rect = NSRect(origin: target, size: scrollView.contentView.bounds.size)
                let origin = textView.textContainerOrigin
                layout.ensureLayout(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
            }
        }

        if restoreSelection {
            let text = textView.string as NSString
            let ranges = selections.map { Self.clamp($0, in: text) }
            let ordered = ranges.sorted { ($0.location, $0.length) < ($1.location, $1.length) }
            var distinct: [NSRange] = []
            for range in ordered {
                if let last = distinct.last, last == range || NSMaxRange(last) > range.location {
                    distinct[distinct.count - 1] = NSUnionRange(last, range)
                } else {
                    distinct.append(range)
                }
            }
            if distinct.isEmpty { distinct = [NSRange(location: 0, length: 0)] }
            textView.setSelectedRanges(distinct.map { NSValue(range: $0) }, affinity: affinity, stillSelecting: false)
        }
        scrollView.contentView.scroll(to: target)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private static func clamp(_ range: NSRange, in text: NSString) -> NSRange {
        let start = TextCoordinateMap.clampToCharacterBoundary(range.location, in: text)
        guard range.length > 0 else { return NSRange(location: start, length: 0) }
        let limit = min(NSMaxRange(range), text.length)
        let end = TextCoordinateMap.clampToCharacterBoundary(limit, in: text)
        let safeEnd = end == limit ? end : NSMaxRange(TextCoordinateMap.composedCharacterRange(at: end, in: text))
        return NSRange(location: start, length: max(0, safeEnd - start))
    }
}
