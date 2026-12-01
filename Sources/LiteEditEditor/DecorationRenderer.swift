import AppKit
import LiteEditSyntax

package enum EditorDecorationLayer: CaseIterable {
    case syntax, semantic, diagnostics, inlayHints
}

@MainActor
package protocol EditorDecorationProvider {
    func render(in storage: NSTextStorage, range: NSRange)
}

@MainActor
struct DecorationRenderer {
    private var layers: [EditorDecorationLayer: any EditorDecorationProvider] = [:]
    var palette: ThemePalette?

    init(palette: ThemePalette? = nil) { self.palette = palette }

    init(engine: any SyntaxHighlightingEngine) {
        setSyntaxEngine(engine)
    }

    mutating func setSyntaxEngine(_ engine: any SyntaxHighlightingEngine) {
        setProvider(SyntaxDecorations(engine: engine, palette: palette), for: .syntax)
    }

    mutating func setProvider(_ provider: (any EditorDecorationProvider)?, for layer: EditorDecorationLayer) {
        layers[layer] = provider
    }

    func render(in storage: NSTextStorage, range: NSRange) {
        render(in: storage, range: range, highlights: nil)
    }

    func render(in storage: NSTextStorage, highlights: SyntaxHighlightBatch, within viewport: NSRange? = nil) {
        let range = viewport.map { NSIntersectionRange(highlights.range, $0) } ?? highlights.range
        guard range.length > 0 else { return }
        render(in: storage, range: range, highlights: highlights)
    }

    private func render(in storage: NSTextStorage, range: NSRange, highlights: SyntaxHighlightBatch?) {
        if layers.isEmpty {
            if let highlights { paint(in: storage, range: range, syntax: highlights.syntax, semantic: highlights.semantic) }
            return
        }

        storage.beginEditing()
        defer { storage.endEditing() }
        if let highlights {
            if let syntax = layers[.syntax] {
                paint(in: storage, range: range, syntax: highlights.syntax, semantic: [])
                syntax.render(in: storage, range: range)
                paint(in: storage, range: range, syntax: [], semantic: highlights.semantic, paintsGaps: false)
            } else {
                paint(in: storage, range: range, syntax: highlights.syntax, semantic: highlights.semantic)
            }
        } else {
            layers[.syntax]?.render(in: storage, range: range)
        }
        for layer in [EditorDecorationLayer.semantic, .diagnostics, .inlayHints] {
            layers[layer]?.render(in: storage, range: range)
        }
    }

    private func paint(in storage: NSTextStorage, range: NSRange, syntax: [SyntaxTokenSpan],
                       semantic: [SemanticTokenSpan], paintsGaps: Bool = true) {
        if let storage = storage as? EditorTextStorage {
            storage.applyForegroundDiff { write in
                diffForeground(in: range, syntax: syntax, semantic: semantic, paintsGaps: paintsGaps,
                               existing: storage.foregroundColor, write: write)
            }
            return
        }

        var editing = false
        defer { if editing { storage.endEditing() } }
        diffForeground(in: range, syntax: syntax, semantic: semantic, paintsGaps: paintsGaps,
                       existing: { storage.attribute(.foregroundColor, at: $0, effectiveRange: $1) as? NSColor }) { color, range in
            if !editing {
                storage.beginEditing()
                editing = true
            }
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }
    }

    private func diffForeground(in range: NSRange, syntax: [SyntaxTokenSpan], semantic: [SemanticTokenSpan],
                                paintsGaps: Bool, existing: (Int, NSRangePointer) -> NSColor?,
                                write: (NSColor, NSRange) -> Void) {
        var existingColor: NSColor?
        var existingEnd = range.location
        var comparedRoles: UInt32 = 0
        var unchangedRoles: UInt32 = 0

        func paintRun(_ role: SyntaxTokenRole, start: Int, end: Int) {
            let color = palette?.color(for: role) ?? Theme.color(for: role)
            let bit = UInt32(1) << role.rawValue
            var start = start
            while start < end {
                if start >= existingEnd {
                    var effectiveRange = NSRange()
                    let nextColor = existing(start, &effectiveRange)
                    if nextColor !== existingColor {
                        existingColor = nextColor
                        comparedRoles = 0
                        unchangedRoles = 0
                    }
                    existingEnd = NSMaxRange(effectiveRange)
                }
                let limit = min(end, existingEnd)
                if comparedRoles & bit == 0 {
                    comparedRoles |= bit
                    if existingColor === color || existingColor == color { unchangedRoles |= bit }
                }
                if unchangedRoles & bit == 0 {
                    write(color, NSRange(location: start, length: limit - start))
                }
                start = limit
            }
        }

        guard !syntax.isEmpty || !semantic.isEmpty else {
            if paintsGaps { paintRun(.plain, start: range.location, end: NSMaxRange(range)) }
            return
        }
        // A compact role buffer composes overlapping captures in paint order.
        // Compare its final runs with storage so interpolations and semantic
        // overlays never reset an otherwise unchanged foreground attribute.
        let coordinates = PaintCoordinates(range: range, syntax: syntax, semantic: semantic)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: coordinates.count) { roles in
            roles.initialize(repeating: paintsGaps ? SyntaxTokenRole.plain.rawValue : UInt8.max)
            let base = roles.baseAddress!
            let end = NSMaxRange(range)
            func assign(_ role: SyntaxTokenRole, in span: NSRange) {
                let start = max(span.location, range.location)
                let limit = min(NSMaxRange(span), end)
                guard start < limit else { return }
                let lower = coordinates.index(of: start)
                let upper = coordinates.index(of: limit)
                base.advanced(by: lower).update(repeating: role.rawValue, count: upper - lower)
            }
            for span in syntax { assign(span.role, in: span.range) }
            for span in semantic { assign(span.role, in: span.range) }

            var start = 0
            var role = roles[0]
            for index in 1..<roles.count where roles[index] != role {
                if let role = SyntaxTokenRole(rawValue: role) {
                    paintRun(role, start: coordinates.offset(at: start), end: coordinates.offset(at: index))
                }
                start = index
                role = roles[index]
            }
            if let role = SyntaxTokenRole(rawValue: role) { paintRun(role, start: coordinates.offset(at: start), end: end) }
        }
    }

    /// For an exceptionally long line, allocate slots at capture boundaries
    /// instead of allocating one byte per character in the entire line.
    private struct PaintCoordinates {
        let range: NSRange
        let boundaries: [Int]

        init(range: NSRange, syntax: [SyntaxTokenSpan], semantic: [SemanticTokenSpan]) {
            self.range = range
            guard range.length > 131_072 else { boundaries = []; return }
            var points = [range.location, NSMaxRange(range)]
            func add(_ span: NSRange) {
                let clipped = NSIntersectionRange(range, span)
                if clipped.length > 0 { points.append(contentsOf: [clipped.location, NSMaxRange(clipped)]) }
            }
            for span in syntax { add(span.range) }
            for span in semantic { add(span.range) }
            boundaries = points.sorted()
        }

        var count: Int { boundaries.isEmpty ? range.length : boundaries.count - 1 }

        func offset(at index: Int) -> Int { boundaries.isEmpty ? range.location + index : boundaries[index] }

        func index(of offset: Int) -> Int {
            guard !boundaries.isEmpty else { return offset - range.location }
            var lower = 0
            var upper = boundaries.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if boundaries[middle] < offset { lower = middle + 1 }
                else { upper = middle }
            }
            return lower
        }
    }
}

private struct SyntaxDecorations: EditorDecorationProvider {
    let engine: any SyntaxHighlightingEngine
    let palette: ThemePalette?

    func render(in storage: NSTextStorage, range: NSRange) {
        engine.enumerateTokens(in: storage.string, range: range) { span in
            if span.role == .plain {
                storage.addAttributes([.foregroundColor: palette?.foreground ?? Theme.foreground, .font: Theme.editorFont],
                                      range: span.range)
            } else {
                storage.addAttribute(.foregroundColor, value: palette?.color(for: span.role) ?? Theme.color(for: span.role),
                                     range: span.range)
            }
        }
    }
}
