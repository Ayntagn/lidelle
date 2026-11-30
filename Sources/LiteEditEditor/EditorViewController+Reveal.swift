import AppKit

extension EditorViewController {
    /// Reveals the first visual fragment of a navigation target, independent of
    /// selection and focus. This keeps Find's field editor active during a jump.
    package func revealRange(_ range: NSRange) {
        guard let text = textView as? EditorTextView,
              let length = text.textStorage?.length, range.fitsUTF16(in: length) else { return }
        revealFold(for: range)
        view.layoutSubtreeIfNeeded()
        updateSyntaxViewport()
        view.layoutSubtreeIfNeeded()
        let height = stickyHeight?.constant
        scrollToExposedFragment(at: range.location, in: text)
        updateSyntaxViewport()
        if height != stickyHeight?.constant {
            view.layoutSubtreeIfNeeded()
            scrollToExposedFragment(at: range.location, in: text)
        }
    }

    private func scrollToExposedFragment(at offset: Int, in text: EditorTextView) {
        guard let target = targetFragment(at: offset, in: text) else { return }
        let clip = scrollView.contentView
        let visible = clip.convert(clip.visibleRect, to: text)
        guard !visible.isEmpty else { return }

        let requestedX = revealDelta(start: target.anchor.minX, end: target.anchor.maxX,
                                     minimum: visible.minX, maximum: visible.maxX)
        let dx = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: requestedX, dy: 0)).minX - clip.bounds.minX
        var upperEdge = visible.minY
        var lowerEdge = visible.maxY
        if let sticky = stickyOverlay, sticky.bounds.height > 0 {
            upperEdge = max(upperEdge, sticky.convert(sticky.bounds, to: text).maxY)
        }
        let shiftedViewport = visible.offsetBy(dx: dx, dy: 0)
        let hud = findHUDRect(in: text)?.offsetBy(dx: dx, dy: 0).intersection(shiftedViewport)
        let intersectsHUD = hud.map { !$0.isEmpty && target.line.maxX > $0.minX && target.line.minX < $0.maxX } ?? false
        if let hud, intersectsHUD {
            let below = lowerEdge - max(upperEdge, hud.maxY)
            let above = hud.minY - upperEdge
            if below < target.line.height, above > below {
                lowerEdge = hud.minY
            } else {
                upperEdge = max(upperEdge, hud.maxY)
            }
        }

        let dy = revealDelta(start: target.line.minY, end: target.line.maxY,
                             minimum: upperEdge, maximum: lowerEdge)
        guard dx != 0 || dy != 0 else { return }
        let proposed = clip.bounds.offsetBy(dx: dx, dy: dy)
        let constrained = clip.constrainBoundsRect(proposed)
        if intersectsHUD, proposed.minY < constrained.minY, proposed.minY < 0 {
            // At the beginning of the document the clip needs room to reveal
            // the first row below a Find HUD that covers the row's glyphs.
            scrollView.contentInsets = NSEdgeInsets(top: ceil(-proposed.minY), left: 0, bottom: 0, right: 0)
        }
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func revealDelta(start: CGFloat, end: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        if start < minimum || end - start > maximum - minimum { return start - minimum }
        if end > maximum { return end - maximum }
        return 0
    }

    private func targetFragment(at offset: Int, in text: EditorTextView) -> (anchor: NSRect, line: NSRect)? {
        guard let layout = text.layoutManager, let container = text.textContainer,
              let length = text.textStorage?.length else { return nil }
        let character = min(offset, max(0, length - 1))
        layout.ensureLayout(forCharacterRange: NSRange(location: character, length: length > 0 ? 1 : 0))
        guard let anchor = text.anchorRect(atUTF16Offset: offset) else { return nil }
        let line: NSRect
        if offset == length, layout.extraLineFragmentTextContainer === container {
            line = layout.extraLineFragmentRect
        } else if length > 0 {
            let glyph = layout.glyphIndexForCharacter(at: character)
            line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        } else {
            return (anchor, anchor)
        }
        let origin = text.textContainerOrigin
        return (anchor, line.offsetBy(dx: origin.x, dy: origin.y).union(anchor))
    }

    private func findHUDRect(in text: EditorTextView) -> NSRect? {
        guard let findHUD, let host = findHUD.superview, !findHUD.isHiddenOrHasHiddenAncestor,
              findHUD.window === text.window, text.window != nil || text.isDescendant(of: host) else { return nil }
        return findHUD.convert(findHUD.bounds, to: text)
    }

    func clearObsoleteFindInset() {
        guard let scrollView, scrollView.contentInsets.top > 0,
              let text = textView as? EditorTextView else { return }
        var needed: CGFloat = 0
        if let hud = findHUDRect(in: text), !hud.isEmpty,
           let target = targetFragment(at: selectedUTF16Range.location, in: text),
           target.line.maxX > hud.minX, target.line.minX < hud.maxX {
            let clip = scrollView.contentView
            let visibleTop = clip.convert(clip.visibleRect, to: text).minY
            needed = ceil(max(0, hud.maxY - visibleTop - target.line.minY))
        }
        if needed < scrollView.contentInsets.top {
            scrollView.contentInsets = NSEdgeInsets(top: needed, left: 0, bottom: 0, right: 0)
        }
    }

    func isExposed(_ anchor: NSRect, in text: EditorTextView) -> Bool {
        let clip = scrollView.contentView
        guard clip.convert(clip.visibleRect, to: text).contains(anchor) else { return false }
        if let sticky = stickyOverlay, sticky.convert(sticky.bounds, to: text).intersects(anchor) { return false }
        if let hud = findHUDRect(in: text), hud.intersects(anchor) { return false }
        return true
    }
}
