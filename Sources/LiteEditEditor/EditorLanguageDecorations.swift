import AppKit

package struct EditorDiagnostic: Equatable, Sendable {
    package enum Severity: Int, Sendable {
        case error = 1, warning, information, hint
    }

    package let range: NSRange
    package let severity: Severity
    package let message: String
    package let source: String?

    package init(range: NSRange, severity: Severity, message: String, source: String? = nil) {
        self.range = range
        self.severity = severity
        self.message = message
        self.source = source
    }
}

extension EditorDiagnostic.Severity {
    var color: NSColor {
        switch self {
        case .error: return .systemRed
        case .warning: return .systemOrange
        case .information: return .systemTeal
        case .hint: return .systemGray
        }
    }
}

package struct EditorInlayHint: Equatable, Sendable {
    package enum Kind: Sendable { case type, parameter, other }

    package let utf16Offset: Int
    package let label: String
    package let kind: Kind
    package let paddingLeft: Bool
    package let paddingRight: Bool

    package init(utf16Offset: Int, label: String, kind: Kind = .other,
                 paddingLeft: Bool = false, paddingRight: Bool = false) {
        self.utf16Offset = utf16Offset
        self.label = label
        self.kind = kind
        self.paddingLeft = paddingLeft
        self.paddingRight = paddingRight
    }
}

@MainActor
struct DiagnosticDecorations {
    static func render(_ diagnostics: [EditorDiagnostic], in storage: NSTextStorage, layout: NSLayoutManager,
                       replacingExisting: Bool, palette: ThemePalette?) {
        guard storage.length > 0 else { return }
        if replacingExisting {
            let range = NSRange(location: 0, length: storage.length)
            layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: range)
            layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: range)
        }
        let source = storage.string as NSString
        for diagnostic in diagnostics.sorted(by: { $0.severity.rawValue > $1.severity.rawValue }) {
            let range = underlineRange(for: diagnostic, in: source)
            let style: NSUnderlineStyle = diagnostic.severity == .error ? .single : [.single, .patternDot]
            let color = palette?.diagnosticColor(for: diagnostic.severity) ?? diagnostic.severity.color
            layout.addTemporaryAttributes([.underlineStyle: style.rawValue, .underlineColor: color],
                                          forCharacterRange: range)
        }
    }

    private static func underlineRange(for diagnostic: EditorDiagnostic, in text: NSString) -> NSRange {
        guard diagnostic.range.length == 0 else { return diagnostic.range }
        let index = min(diagnostic.range.location, text.length - 1)
        return text.rangeOfComposedCharacterSequence(at: index)
    }
}

/// Paints labels using TextKit coordinates. It owns no layout or storage state.
@MainActor
struct InlayHintOverlay {
    struct Placement {
        let label: String
        let kind: EditorInlayHint.Kind
        let rect: NSRect
        let marker: NSRect?
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    private let hints: [EditorInlayHint]

    init(_ hints: [EditorInlayHint] = []) {
        self.hints = hints.sorted { $0.utf16Offset < $1.utf16Offset }
    }

    func placements(in viewport: NSRect, textView: NSTextView) -> [Placement] {
        guard !hints.isEmpty, let layout = textView.layoutManager,
              let container = textView.textContainer, let storage = textView.textStorage,
              storage.length > 0, !viewport.isEmpty else { return [] }
        let text = storage.string as NSString
        let origin = textView.textContainerOrigin
        let visible = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: visible, in: container)
        let showsExtraLine = layout.extraLineFragmentTextContainer === container &&
            visible.intersects(layout.extraLineFragmentRect)
        guard glyphs.length > 0 || showsExtraLine else { return [] }
        let characters = glyphs.length > 0 ? layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            : NSRange(location: text.length, length: 0)
        let endOfViewport = showsExtraLine ? text.length : NSMaxRange(characters)
        var low = 0
        var high = hints.count
        while low < high {
            let middle = low + (high - low) / 2
            if hints[middle].utf16Offset < characters.location { low = middle + 1 } else { high = middle }
        }

        var placements: [Placement] = []
        var nextBadgeX: CGFloat = 0
        var lastLineY: CGFloat?
        for hint in hints[low...].prefix(while: { $0.utf16Offset <= endOfViewport }) {
            let offset = hint.utf16Offset
            let index = min(offset, text.length - 1)
            let usesExtraLine = offset == text.length && showsExtraLine
            let position: NSRect
            let line: NSRect
            let lineEnd: Int
            if usesExtraLine {
                line = layout.extraLineFragmentUsedRect
                position = line
                lineEnd = text.length
            } else {
                guard NSLocationInRange(index, characters) else { continue }
                let glyph = layout.glyphIndexForCharacter(at: index)
                var lineGlyphs = NSRange()
                line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs,
                                                   withoutAdditionalLayout: true)
                guard lineGlyphs.length > 0 else { continue }
                lineEnd = NSMaxRange(layout.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil))
                position = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            }
            let x = usesExtraLine ? line.minX : offset == text.length ? position.maxX : position.minX
            if lastLineY != line.minY {
                nextBadgeX = 0
                lastLineY = line.minY
            }
            let label = hint.label.split(whereSeparator: \.isNewline).joined(separator: " ")
            guard !label.isEmpty else { continue }
            let width = min(180, ceil(label.size(withAttributes: [.font: Self.font]).width) + 8
                            + (hint.paddingRight ? 3 : 0))
            let height = ceil(Self.font.ascender - Self.font.descender) + 2
            let leading = hint.paddingLeft ? CGFloat(4) : CGFloat(1)
            let preferred = x + leading
            var endOfSpace = line.maxX
            var next = offset
            while next < lineEnd, [0x20, 0x09].contains(text.character(at: next)) { next += 1 }
            if next == offset {
                endOfSpace = x
            } else if next < lineEnd {
                let nextGlyph = layout.glyphIndexForCharacter(at: next)
                let nextRect = layout.boundingRect(forGlyphRange: NSRange(location: nextGlyph, length: 1), in: container)
                if nextRect.minY == position.minY { endOfSpace = nextRect.minX }
            }
            let inline = preferred >= nextBadgeX && preferred + width <= endOfSpace
            let labelX = inline ? preferred : max(line.maxX + 6, preferred, nextBadgeX)
            let rect = NSRect(x: labelX + origin.x, y: line.midY + origin.y - height / 2,
                              width: width, height: height)
            nextBadgeX = labelX + width + 3
            let marker = inline ? nil : NSRect(x: x + origin.x, y: line.maxY + origin.y - 2, width: 2, height: 2)
            if rect.intersects(viewport) || marker?.intersects(viewport) == true {
                placements.append(Placement(label: label, kind: hint.kind, rect: rect, marker: marker))
            }
        }
        return placements
    }

    func draw(in dirtyRect: NSRect, textView: NSTextView, palette: ThemePalette?) {
        guard !hints.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        for placement in placements(in: textView.visibleRect, textView: textView) {
            let color: NSColor
            switch placement.kind {
            case .type: color = palette?.color(for: .type) ?? Theme.type
            case .parameter: color = palette?.color(for: .parameter) ?? Theme.member
            case .other: color = palette?.gutterActiveText ?? Theme.gutterActiveText
            }
            if let marker = placement.marker, marker.intersects(dirtyRect) {
                color.setFill()
                NSBezierPath(ovalIn: marker).fill()
            }
            guard placement.rect.intersects(dirtyRect) else { continue }
            (palette?.background ?? Theme.gutterBg).setFill()
            NSBezierPath(roundedRect: placement.rect, xRadius: 4, yRadius: 4).fill()
            placement.label.draw(in: placement.rect.insetBy(dx: 4, dy: 0), withAttributes: [
                .font: Self.font, .foregroundColor: color, .paragraphStyle: paragraph,
            ])
        }
    }
}
