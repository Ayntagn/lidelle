import AppKit
import LiteEditCore

final class EditorOverviewBarView: NSView {
    static let added: UInt8 = 1 << 0
    static let modified: UInt8 = 1 << 1
    static let deleted: UInt8 = 1 << 2
    static let error: UInt8 = 1 << 3
    static let warning: UInt8 = 1 << 4
    static let find: UInt8 = 1 << 5

    var onGeometryChange: (() -> Void)?
    var onScrub: ((CGFloat) -> Void)?
    var palette: ThemePalette? { didSet { needsDisplay = true } }
    var ticks: [UInt8] = [] { didSet { needsDisplay = true } }
    var viewport: ClosedRange<CGFloat> = 0...1 { didSet { if oldValue != viewport { needsDisplay = true } } }
    var cursorRatio: CGFloat = 0 { didSet { if oldValue != cursorRatio { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private var scale: CGFloat { window?.backingScaleFactor ?? 1 }
    var pixelCount: Int { max(0, Int((bounds.height * scale).rounded(.down))) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Document Overview")
        setAccessibilityMinValue(0)
        setAccessibilityMaxValue(100)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        onGeometryChange?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onGeometryChange?()
    }

    override func accessibilityValue() -> Any? { Int(viewport.lowerBound * 100) }

    override func accessibilityPerformIncrement() -> Bool { step(0.08); return true }
    override func accessibilityPerformDecrement() -> Bool { step(-0.08); return true }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .upArrow, .pageUp: step(-0.08)
        case .downArrow, .pageDown: step(0.08)
        case .home: onScrub?(0)
        case .end: onScrub?(1)
        default: super.keyDown(with: event)
        }
    }

    private func step(_ amount: CGFloat) {
        let middle = (viewport.lowerBound + viewport.upperBound) / 2
        onScrub?(min(1, max(0, middle + amount)))
    }

    override func mouseDown(with event: NSEvent) { scrub(event) }
    override func mouseDragged(with event: NSEvent) { scrub(event) }

    private func scrub(_ event: NSEvent) {
        guard bounds.height > 0 else { return }
        // Direct scrolling follows the pointer and works with Reduce Motion.
        onScrub?(min(1, max(0, convert(event.locationInWindow, from: nil).y / bounds.height)))
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        rect.clip()
        defer { NSGraphicsContext.restoreGraphicsState() }

        (palette?.gutterBackground ?? Theme.gutterBg).withAlphaComponent(0.72).setFill()
        rect.fill()
        let thumbY = viewport.lowerBound * bounds.height
        let thumbHeight = min(bounds.height, max(4, (viewport.upperBound - viewport.lowerBound) * bounds.height))
        let thumb = NSRect(x: 1, y: min(thumbY, bounds.height - thumbHeight), width: bounds.width - 2, height: thumbHeight)
        (palette?.foreground ?? Theme.foreground).withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 2, yRadius: 2).fill()

        let pixel = 1 / scale
        let colors: [(UInt8, NSColor)] = [
            (Self.added, Theme.gitAdded), (Self.modified, Theme.gitModified), (Self.deleted, Theme.gitDeleted),
            (Self.warning, palette?.diagnosticColor(for: .warning) ?? .systemOrange),
            (Self.error, palette?.diagnosticColor(for: .error) ?? .systemRed),
            (Self.find, Theme.overviewFind),
        ]
        for (index, mask) in ticks.enumerated() where mask != 0 {
            let y = CGFloat(index) * pixel
            guard y >= rect.minY - pixel, y < rect.maxY else { continue }
            for (bit, color) in colors where mask & bit != 0 {
                let x: CGFloat = bit <= Self.deleted ? 2 : (bit == Self.find ? 8 : 5)
                color.setFill()
                NSRect(x: x, y: y, width: 2, height: pixel).fill()
            }
        }
        (palette?.cursor ?? Theme.cursor).setFill()
        NSRect(x: 1, y: min(bounds.height - pixel, cursorRatio * bounds.height),
               width: bounds.width - 2, height: pixel).fill()
    }

    static func bin(for line: Int, lineCount: Int, count: Int) -> Int {
        let total = max(1, lineCount)
        return min(count - 1, (min(total, max(1, line)) - 1) * count / total)
    }

    static func bins(count: Int, lineCount: Int, changes: [LineChangeMarker],
                     diagnostics: [Int: EditorDiagnostic.Severity]) -> [UInt8] {
        guard count > 0 else { return [] }
        var result = [UInt8](repeating: 0, count: count)
        if changes.isEmpty, diagnostics.isEmpty { return result }
        // Each source covers at most the display height, even for large hunks.
        var coverage = [IndexSet(), IndexSet(), IndexSet()]
        for marker in changes {
            let start = bin(for: marker.line, lineCount: lineCount, count: count)
            let end = bin(for: marker.endLine, lineCount: lineCount, count: count)
            let channel: Int
            switch marker.kind {
            case .added: channel = 0
            case .modified: channel = 1
            case .deleted: channel = 2
            }
            if start <= end { coverage[channel].insert(integersIn: start...end) }
        }
        for (channel, indices) in coverage.enumerated() {
            for i in indices { result[i] |= 1 << channel }
        }
        for (line, severity) in diagnostics {
            let i = bin(for: line, lineCount: lineCount, count: count)
            if severity == .error { result[i] |= error }
            if severity == .warning { result[i] |= warning }
        }
        return result
    }
}
