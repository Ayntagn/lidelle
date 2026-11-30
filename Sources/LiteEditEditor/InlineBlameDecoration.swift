import AppKit
import LiteEditCore

struct InlineBlameDecoration: Equatable {
    let range: NSRange
    let contentEnd: Int
    private let label: NSAttributedString
    private let labelSize: NSSize

    init(text: String, range: NSRange, contentEnd: Int) {
        self.range = range
        self.contentEnd = contentEnd
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ])
        labelSize = label.size()
    }

    @MainActor
    func drawing(in view: EditorTextView) -> (rect: NSRect, text: NSAttributedString)? {
        guard !view.isComposing, let layout = view.layoutManager, let storage = view.textStorage,
              range.length > 0, NSMaxRange(range) <= storage.length else { return nil }
        let caret = view.selectedRange().location
        guard NSLocationInRange(caret, range) || (caret == storage.length && caret == contentEnd) else { return nil }

        let offset = max(range.location, contentEnd - 1)
        guard offset < layout.firstUnlaidCharacterIndex() else { return nil }
        let glyph = layout.glyphIndexForCharacter(at: offset)
        let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
        let origin = view.textContainerOrigin
        let viewport = view.visibleRect
        let x = used.maxX + origin.x + 16
        let width = viewport.maxX - x - 8
        guard width >= 24, x >= viewport.minX else { return nil }

        let rect = NSRect(x: x, y: used.minY + origin.y + (used.height - labelSize.height) / 2,
                          width: min(width, ceil(labelSize.width)), height: ceil(labelSize.height))
        guard used.height >= 1, rect.intersects(viewport) else { return nil }
        return (rect, label)
    }
}

extension EditorViewController {
    package var inlineBlameCurrentLine: Int { coordinates().uiLine(atUTF16Offset: navigationOffset) }

    /// Git's line numbering follows LF. Skip buffers whose UI lines use
    /// standalone CR or Unicode separators.
    package func inlineBlameRange(line: Int) -> NSRange? {
        let map = coordinates()
        guard let range = map.lineRange(forOneBasedLine: line),
              map.lfPosition(atUTF16Offset: range.location)?.line == line - 1 else { return nil }
        return range
    }

    package func clearInlineBlame() {
        (textView as? EditorTextView)?.inlineBlame = nil
        (textView as? EditorTextView)?.onInlineBlameClick = nil
        (textView as? EditorTextView)?.inlineBlameMenu = nil
    }

    package func setInlineBlame(_ text: String, for id: DocumentID, revision: Int, line: Int,
                                menu: (() -> NSMenu?)? = nil, onClick: @escaping () -> Void) {
        guard settings?.inlineBlameEnabled == true, let document = boundDocument,
              document.id == id, document.revision == revision, !document.isAssetPlaceholder,
              let view = textView as? EditorTextView, let range = inlineBlameRange(line: line),
              range.length > 0, let storage = view.textStorage else { return }
        var contentEnd = range.location
        (storage.string as NSString).getLineStart(nil, end: nil, contentsEnd: &contentEnd, for: range)
        view.inlineBlame = InlineBlameDecoration(text: text, range: range, contentEnd: contentEnd)
        view.onInlineBlameClick = onClick
        view.inlineBlameMenu = menu
    }
}
