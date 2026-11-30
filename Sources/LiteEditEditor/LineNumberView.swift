import AppKit

/// Line number gutter drawn alongside the visible TextKit line fragments.
final class LineNumberView: NSView {
    private weak var textView: NSTextView?
    private let lineNumberAtOffset: (Int) -> Int
    var diagnosticSeverities: [Int: EditorDiagnostic.Severity] = [:] {
        didSet { needsDisplay = true }
    }
    var onDiagnosticClick: ((Int) -> Void)?
    var blameLabels: [Int: String] = [:] {
        didSet { needsDisplay = true }
    }
    var showsBlame = false {
        didSet {
            guard oldValue != showsBlame else { return }
            gutterWidth.constant = showsBlame ? 192 : 48
            toolTip = showsBlame ? "Click a blame annotation to inspect its commit" : nil
            needsDisplay = true
        }
    }
    var onBlameClick: ((Int) -> Void)?
    private var gutterWidth: NSLayoutConstraint!
    private var background = Theme.gutterBg
    private var foreground = Theme.gutterText
    private var activeForeground = Theme.gutterActiveText
    private var palette: ThemePalette?
    private(set) var drawsBackground = true

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { drawsBackground }

    init(textView: NSTextView, lineNumberAtOffset: @escaping (Int) -> Int) {
        self.textView = textView
        self.lineNumberAtOffset = lineNumberAtOffset
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        gutterWidth = widthAnchor.constraint(equalToConstant: 48)
        gutterWidth.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func applyTheme(_ palette: ThemePalette?, drawsBackground: Bool) {
        self.palette = palette
        self.drawsBackground = drawsBackground
        if let palette {
            background = palette.gutterBackground
            foreground = palette.gutterText
            activeForeground = palette.gutterActiveText
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if drawsBackground {
            background.setFill()
            dirtyRect.fill()
        }

        guard let tv = textView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer else {
            drawNumber(1, y: 8, active: true)
            return
        }

        let string = tv.string as NSString
        let containerOrigin = tv.textContainerOrigin

        if string.length == 0 {
            let y = containerOrigin.y - scrollOffset
            drawNumber(1, y: y, active: true)
            drawDiagnostic(on: 1, y: y, height: Theme.editorFont.pointSize + 2)
            return
        }

        let selectedRange = tv.selectedRange()
        guard let sv = tv.enclosingScrollView else { return }
        let visibleRect = sv.contentView.bounds.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)

        let yOffset = scrollOffset
        let hasExtraLine = lm.extraLineFragmentTextContainer === tc
        var gi = glyphRange.location
        while gi < NSMaxRange(glyphRange) {
            var effectiveRange = NSRange()
            let fragRect = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: &effectiveRange)
            let cr = lm.characterRange(forGlyphRange: effectiveRange, actualGlyphRange: nil)
            let lr = string.lineRange(for: NSRange(location: cr.location, length: 0))

            if cr.location == lr.location {
                let y = fragRect.origin.y + containerOrigin.y - yOffset
                let atEnd = !hasExtraLine && selectedRange.location == string.length && NSMaxRange(lr) == string.length
                let active = NSLocationInRange(selectedRange.location, lr) || atEnd
                let number = lineNumberAtOffset(cr.location)
                drawNumber(number, y: y, active: active)
                drawDiagnostic(on: number, y: y, height: fragRect.height)
                drawBlame(on: number, y: y, height: fragRect.height)
            }
            gi = NSMaxRange(effectiveRange)
        }

        if hasExtraLine {
            let line = lineNumberAtOffset(string.length)
            let fragment = lm.extraLineFragmentRect
            let y = fragment.minY + containerOrigin.y - yOffset
            if y + fragment.height >= dirtyRect.minY, y < dirtyRect.maxY {
                drawNumber(line, y: y, active: selectedRange.location == string.length)
                drawDiagnostic(on: line, y: y, height: fragment.height)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let inBlameColumn = !blameLabels.isEmpty && point.x >= 14 && point.x < bounds.width - 48
        let inDiagnosticColumn = point.x < 12 && !diagnosticSeverities.isEmpty
        guard (inBlameColumn || inDiagnosticColumn), let view = textView,
              let layout = view.layoutManager, let container = view.textContainer else {
            super.mouseDown(with: event)
            return
        }
        let location = NSRect(x: 0, y: point.y + scrollOffset - view.textContainerOrigin.y, width: 36, height: 1)
        let glyphs = layout.glyphRange(forBoundingRect: location, in: container)
        let offset: Int
        if glyphs.length > 0 {
            offset = layout.characterIndexForGlyph(at: glyphs.location)
        } else {
            offset = view.textStorage?.length ?? 0
        }
        let line = lineNumberAtOffset(offset)
        if inBlameColumn, glyphs.length > 0, blameLabels[line] != nil {
            onBlameClick?(line)
        } else if inDiagnosticColumn, diagnosticSeverities[line] != nil {
            onDiagnosticClick?(line)
        }
    }

    private var scrollOffset: CGFloat {
        textView?.enclosingScrollView?.contentView.bounds.origin.y ?? 0
    }

    private func drawNumber(_ num: Int, y: CGFloat, active: Bool) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Theme.lineNumFont,
            .foregroundColor: active ? activeForeground : foreground
        ]
        let str = "\(num)" as NSString
        let sz = str.size(withAttributes: attrs)
        let pt = NSPoint(x: bounds.width - sz.width - 10,
                         y: y + (Theme.editorFont.ascender - sz.height) / 2 + 2)
        str.draw(at: pt, withAttributes: attrs)
    }

    private func drawDiagnostic(on line: Int, y: CGFloat, height: CGFloat) {
        guard let severity = diagnosticSeverities[line] else { return }
        (palette?.diagnosticColor(for: severity) ?? severity.color).setFill()
        NSBezierPath(ovalIn: NSRect(x: 4, y: y + (height - 5) / 2, width: 5, height: 5)).fill()
    }

    private func drawBlame(on line: Int, y: CGFloat, height: CGFloat) {
        guard bounds.width > 68, let label = blameLabels[line] else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let font = Theme.lineNumFont
        (label as NSString).draw(
            in: NSRect(x: 15, y: y + (height - font.pointSize) / 2 - 1,
                       width: bounds.width - 68, height: height),
            withAttributes: [.font: font, .foregroundColor: foreground, .paragraphStyle: style])
    }
}
