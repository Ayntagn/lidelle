import AppKit
import LiteEditCore

/// Line number gutter drawn alongside the visible TextKit line fragments.
final class LineNumberView: NSView {
    private weak var textView: NSTextView?
    private let lineNumberAtOffset: (Int) -> Int
    var diagnosticSeverities: [Int: EditorDiagnostic.Severity] = [:] {
        didSet { needsDisplay = true }
    }
    var lineChanges: [LineChangeMarker] = [] { didSet { needsDisplay = true } }
    weak var foldState: PaneFoldState?
    var onFoldClick: ((Int) -> Void)?
    var showsFolds = false {
        didSet {
            guard oldValue != showsFolds else { return }
            updateWidth()
        }
    }
    var onLineChangeClick: ((Int) -> Void)?
    var lineChangeMenu: ((Int) -> NSMenu?)?
    var requestedWidth: CGFloat { gutterWidth.constant }
    var lineNumberOffset = 0 { didSet { updateWidth() } }
    var onDiagnosticClick: ((Int) -> Void)?
    var blameLabels: [Int: String] = [:] {
        didSet { needsDisplay = true }
    }
    var showsBlame = false {
        didSet {
            guard oldValue != showsBlame else { return }
            updateWidth()
            toolTip = showsBlame ? "Click a blame annotation to inspect its commit" : nil
            needsDisplay = true
        }
    }
    var onBlameClick: ((Int) -> Void)?
    private var gutterWidth: NSLayoutConstraint!
    private func updateWidth() {
        let digits = CGFloat(max(4, String(lineNumberOffset).count))
        gutterWidth.constant = max(48, ceil(digits * digitSize.width) + 20) + (showsBlame ? 144 : 0) + (showsFolds ? 12 : 0)
        needsDisplay = true
    }

    private var background = Theme.gutterBg
    private var foreground = Theme.gutterText
    private var activeForeground = Theme.gutterActiveText
    private var numberAttributes: [NSAttributedString.Key: Any] = [.font: Theme.lineNumFont, .foregroundColor: Theme.gutterText]
    private var activeNumberAttributes: [NSAttributedString.Key: Any] = [.font: Theme.lineNumFont, .foregroundColor: Theme.gutterActiveText]
    private var blameAttributes: [NSAttributedString.Key: Any] = [
        .font: Theme.lineNumFont, .foregroundColor: Theme.gutterText, .paragraphStyle: truncatingStyle,
    ]
    private static let truncatingStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private var digitSize = NSSize.zero
    private var numberOffset: CGFloat = 0
    private var palette: ThemePalette?
    private(set) var drawsBackground = true
    private var selectedLine: Int?
    private var drawnSelectionBand = NSRect.zero
    private var editBand: NSRect?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { drawsBackground }

    init(textView: NSTextView, lineNumberAtOffset: @escaping (Int) -> Int) {
        self.textView = textView
        self.lineNumberAtOffset = lineNumberAtOffset
        super.init(frame: .zero)
        clipsToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        gutterWidth = widthAnchor.constraint(equalToConstant: 48)
        gutterWidth.isActive = true
        applyFontSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyFontSize() {
        let font = Theme.lineNumFont
        numberAttributes[.font] = font
        activeNumberAttributes[.font] = font
        blameAttributes[.font] = font
        digitSize = "0".size(withAttributes: numberAttributes)
        numberOffset = (Theme.editorFont.ascender - digitSize.height) / 2 + 2
        updateWidth()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func applyTheme(_ palette: ThemePalette?, drawsBackground: Bool) {
        self.palette = palette
        self.drawsBackground = drawsBackground
        background = palette?.gutterBackground ?? Theme.gutterBg
        foreground = palette?.gutterText ?? Theme.gutterText
        activeForeground = palette?.gutterActiveText ?? Theme.gutterActiveText
        numberAttributes[.foregroundColor] = foreground
        activeNumberAttributes[.foregroundColor] = activeForeground
        blameAttributes[.foregroundColor] = foreground
        needsDisplay = true
    }

    func invalidateSelectionChange() {
        guard let offset = textView?.selectedRange().location else { return }
        let line = lineNumberAtOffset(offset)
        guard line != selectedLine else { return }
        selectedLine = line
        invalidateBand(drawnSelectionBand)
        if let band = lineBand(at: offset, includesWraps: false) { invalidateBand(band) }
    }

    func captureEditBand(at offset: Int?) {
        editBand = offset.flatMap { lineBand(at: $0, includesWraps: true) }
    }

    func invalidateEdit(at offset: Int?, lineCountChanged: Bool) {
        let previous = editBand
        editBand = nil
        invalidateSelectionChange()
        guard !lineCountChanged, let offset else { needsDisplay = true; return }
        let current = lineBand(at: offset, includesWraps: true)
        if let previous, let current, previous != current {
            let start = min(previous.minY, current.minY)
            invalidateBand(NSRect(x: bounds.minX, y: start, width: bounds.width, height: max(0, bounds.maxY - start)))
        } else if let band = current ?? previous {
            invalidateBand(band)
        }
    }

    private func lineBand(at offset: Int, includesWraps: Bool) -> NSRect? {
        guard let view = textView as? EditorTextView, let storage = view.textStorage,
              (0...storage.length).contains(offset) else { return nil }
        var start = 0
        var end = 0
        (storage.string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: offset, length: 0))
        guard let first = view.laidOutLineFragment(at: start) else { return nil }
        let last = includesWraps ? view.laidOutLineFragment(at: max(start, end - 1)) ?? first : first
        return NSRect(x: bounds.minX, y: first.minY - scrollOffset, width: bounds.width, height: last.maxY - first.minY)
    }

    private func invalidateBand(_ band: NSRect) {
        let damage = bounds.intersection(band)
        if !damage.isEmpty { setNeedsDisplay(damage) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        rect.clip()
        defer { NSGraphicsContext.restoreGraphicsState() }

        if drawsBackground {
            background.setFill()
            rect.fill()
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
            drawLineChange(on: 1, y: y, height: Theme.editorLineHeight, firstFragment: true)
            drawDiagnostic(on: 1, y: y, height: Theme.editorLineHeight)
            return
        }

        let selectedRange = tv.selectedRange()
        guard let sv = tv.enclosingScrollView else { return }
        let visible = sv.contentView.bounds
        let yOffset = visible.minY
        let viewportStrip = NSRect(x: visible.minX - containerOrigin.x, y: rect.minY + yOffset - containerOrigin.y,
                                   width: visible.width, height: rect.height)
        let glyphRange = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: viewportStrip, in: tc)
        let hasExtraLine = lm.extraLineFragmentTextContainer === tc
        var gi = glyphRange.location
        while gi < NSMaxRange(glyphRange) {
            var effectiveRange = NSRange()
            let fragRect = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: &effectiveRange,
                                              withoutAdditionalLayout: true)
            guard NSMaxRange(effectiveRange) > gi else { break }
            gi = NSMaxRange(effectiveRange)
            guard fragRect.height > 0, fragRect.maxY > viewportStrip.minY,
                  fragRect.minY < viewportStrip.maxY else { continue }
            let start = lm.characterIndexForGlyph(at: effectiveRange.location)
            let offset = NSRange(location: start, length: 0)
            guard foldState?.touchesHidden(offset) != true else { continue }
            let lr = string.lineRange(for: offset)

            let y = fragRect.origin.y + containerOrigin.y - yOffset
            let first = start == lr.location
            let number = first || !lineChanges.isEmpty ? lineNumberAtOffset(start) : 0
            if !lineChanges.isEmpty {
                drawLineChange(on: number, y: y, height: fragRect.height, firstFragment: first)
            }
            if first {
                let atEnd = !hasExtraLine && selectedRange.location == string.length && NSMaxRange(lr) == string.length
                let active = NSLocationInRange(selectedRange.location, lr) || atEnd
                if active {
                    selectedLine = number
                    drawnSelectionBand = NSRect(x: bounds.minX, y: y, width: bounds.width, height: fragRect.height)
                }
                drawNumber(number, y: y, active: active)
                drawDiagnostic(on: number, y: y, height: fragRect.height)
                drawBlame(on: number, y: y, height: fragRect.height)
                drawFold(on: number, y: y, height: fragRect.height)
            }
        }

        if hasExtraLine {
            let fragment = lm.extraLineFragmentRect
            let y = fragment.minY + containerOrigin.y - yOffset
            if y + fragment.height > rect.minY, y < rect.maxY {
                let line = lineNumberAtOffset(string.length)
                let active = selectedRange.location == string.length
                if active {
                    selectedLine = line
                    drawnSelectionBand = NSRect(x: bounds.minX, y: y, width: bounds.width, height: fragment.height)
                }
                drawNumber(line, y: y, active: active)
                drawDiagnostic(on: line, y: y, height: fragment.height)
                drawLineChange(on: line, y: y, height: fragment.height, firstFragment: true)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let inFoldColumn = showsFolds && (12..<24).contains(point.x)
        let inBlameColumn = !blameLabels.isEmpty && point.x >= (showsFolds ? 24 : 14) && point.x < bounds.width - 48
        let inDiagnosticColumn = point.x < 12 && !diagnosticSeverities.isEmpty
        let inChangeColumn = point.x >= bounds.width - 7 && !lineChanges.isEmpty
        guard (inFoldColumn || inBlameColumn || inDiagnosticColumn || inChangeColumn), let view = textView,
              let layout = view.layoutManager, let container = view.textContainer else {
            super.mouseDown(with: event)
            return
        }
        let location = NSRect(x: view.enclosingScrollView?.contentView.bounds.minX ?? 0, y: point.y + scrollOffset - view.textContainerOrigin.y, width: 36, height: 1)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: location, in: container)
        let offset: Int
        if glyphs.length > 0 {
            offset = layout.characterIndexForGlyph(at: glyphs.location)
        } else {
            offset = view.textStorage?.length ?? 0
        }
        let line = lineNumberAtOffset(offset)
        if inFoldColumn, foldState?.regions[line] != nil, glyphs.length > 0 {
            let fragment = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let header = (view.string as NSString).lineRange(for: NSRange(location: offset, length: 0))
            let firstGlyph = layout.glyphIndexForCharacter(at: header.location)
            let firstFragment = layout.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil)
            let localY = point.y + scrollOffset - view.textContainerOrigin.y
            if fragment.minY == firstFragment.minY && (fragment.minY..<fragment.maxY).contains(localY) {
                onFoldClick?(line)
            }
        } else if inChangeColumn, hasLineChange(on: line) {
            if glyphs.length > 0 || view.string.isEmpty || layout.extraLineFragmentRect.offsetBy(
                dx: 0, dy: view.textContainerOrigin.y - scrollOffset).contains(NSPoint(x: 0, y: point.y)) {
                onLineChangeClick?(line)
            }
        } else if inBlameColumn, glyphs.length > 0, blameLabels[line] != nil {
            onBlameClick?(line)
        } else if inDiagnosticColumn, diagnosticSeverities[line] != nil {
            onDiagnosticClick?(line)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if point.x >= bounds.width - 7, let line = line(at: point.y), hasLineChange(on: line),
           let menu = lineChangeMenu?(line) { return menu }
        return super.menu(for: event)
    }

    private func line(at y: CGFloat) -> Int? {
        guard let view = textView, let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let vertical = y + scrollOffset - view.textContainerOrigin.y
        let rect = NSRect(x: view.enclosingScrollView?.contentView.bounds.minX ?? 0, y: vertical, width: 36, height: 1)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        if glyphs.length > 0 { return lineNumberAtOffset(layout.characterIndexForGlyph(at: glyphs.location)) }
        if view.string.isEmpty || (layout.extraLineFragmentRect.minY..<layout.extraLineFragmentRect.maxY).contains(vertical) {
            return lineNumberAtOffset(view.textStorage?.length ?? 0)
        }
        return nil
    }

    private func firstChangeMarker(on line: Int) -> Int {
        var lower = 0
        var upper = lineChanges.count
        while lower < upper {
            let index = (lower + upper) / 2
            if lineChanges[index].endLine < line { lower = index + 1 } else { upper = index }
        }
        return lower
    }

    func hasLineChange(on line: Int) -> Bool {
        let first = firstChangeMarker(on: line)
        return first < lineChanges.count && lineChanges[first].line <= line
    }

    private func drawLineChange(on line: Int, y: CGFloat, height: CGFloat, firstFragment: Bool) {
        for marker in lineChanges[firstChangeMarker(on: line)...].prefix(while: { $0.line <= line }) {
            let x = bounds.width - 3
            switch marker.kind {
            case .added, .modified:
                (marker.kind == .added ? Theme.gitAdded : Theme.gitModified).setFill()
                NSRect(x: x, y: y.rounded(), width: 3, height: (y + height).rounded() - y.rounded()).fill()
            case .deleted where firstFragment:
                Theme.gitDeleted.setFill()
                let tick = NSBezierPath()
                tick.move(to: NSPoint(x: x - 3, y: y + 1))
                tick.line(to: NSPoint(x: x + 3, y: y + 1))
                tick.line(to: NSPoint(x: x + 3, y: y + 5))
                tick.close()
                tick.fill()
            case .deleted:
                break
            }
        }
    }

    private var scrollOffset: CGFloat {
        textView?.enclosingScrollView?.contentView.bounds.origin.y ?? 0
    }

    private func drawNumber(_ num: Int, y: CGFloat, active: Bool) {
        let str = "\(num + lineNumberOffset)" as NSString
        let pt = NSPoint(x: bounds.width - digitSize.width * CGFloat(str.length) - 10, y: y + numberOffset)
        str.draw(at: pt, withAttributes: active ? activeNumberAttributes : numberAttributes)
    }

    private func drawDiagnostic(on line: Int, y: CGFloat, height: CGFloat) {
        guard let severity = diagnosticSeverities[line] else { return }
        (palette?.diagnosticColor(for: severity) ?? severity.color).setFill()
        NSBezierPath(ovalIn: NSRect(x: 4, y: y + (height - 5) / 2, width: 5, height: 5)).fill()
    }

    private func drawFold(on line: Int, y: CGFloat, height: CGFloat) {
        guard showsFolds, let foldState, foldState.regions[line] != nil else { return }
        let center = (y + height / 2).rounded()
        let path = NSBezierPath()
        if foldState.isCollapsed(line: line) {
            activeForeground.setStroke()
            path.move(to: NSPoint(x: 16, y: center - 3))
            path.line(to: NSPoint(x: 19, y: center))
            path.line(to: NSPoint(x: 16, y: center + 3))
        } else {
            foreground.setStroke()
            path.move(to: NSPoint(x: 14, y: center - 1))
            path.line(to: NSPoint(x: 17, y: center + 2))
            path.line(to: NSPoint(x: 20, y: center - 1))
        }
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    private func drawBlame(on line: Int, y: CGFloat, height: CGFloat) {
        guard bounds.width > 68, let label = blameLabels[line] else { return }
        (label as NSString).draw(
            in: NSRect(x: showsFolds ? 25 : 15, y: y + (height - Theme.lineNumFont.pointSize) / 2 - 1,
                       width: bounds.width - 68, height: height),
            withAttributes: blameAttributes)
    }
}
