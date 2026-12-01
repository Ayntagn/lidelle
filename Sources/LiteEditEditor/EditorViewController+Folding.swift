import AppKit
import LiteEditCore
import LiteEditSyntax

@MainActor
final class PaneFoldState: NSObject, @preconcurrency NSLayoutManagerDelegate {
    private(set) var regions: [Int: FoldRegion] = [:]
    private(set) var collapsed: [Int: NSRange] = [:]
    private var hidden: [NSRange] = []
    private var headersByBodyStart: [Int: Int] = [:]
    var hasHiddenText: Bool { !hidden.isEmpty }
    private var revision: Int?
    private var language: DocumentLanguage?
    private var tabWidth: Int?

    var hasCurrentStructure: Bool { revision != nil }

    func refresh(_ regions: [FoldRegion], document: Document, tabWidth: Int, in view: NSTextView) -> Bool {
        guard revision != document.revision || language != document.language || self.tabWidth != tabWidth else { return false }
        let languageChanged = language != document.language
        revision = document.revision
        language = document.language
        self.tabWidth = tabWidth
        let newRegions = Dictionary(regions.map { ($0.startLine, $0) }, uniquingKeysWith: {
            $0.endUTF16 >= $1.endUTF16 ? $0 : $1
        })
        let indicatorsChanged = self.regions.count != newRegions.count || self.regions.keys.contains { newRegions[$0] == nil }
        self.regions = newRegions
        guard !collapsed.isEmpty else { return indicatorsChanged }
        let source = view.string as NSString
        let byBodyStart = Dictionary(self.regions.values.map { (body(of: $0, in: source).location, $0) },
                                     uniquingKeysWith: { first, _ in first })
        var next: [Int: NSRange] = [:]
        if !languageChanged {
            for body in collapsed.values {
                if let region = byBodyStart[body.location] {
                    next[region.startLine] = self.body(of: region, in: source)
                }
            }
        }
        let collapsedChanged = next != collapsed
        replaceCollapsed(next, in: view)
        return indicatorsChanged || collapsedChanged
    }

    func discardStaleLanguage(_ document: Document, in view: NSTextView) {
        guard let language, language != document.language else { return }
        invalidateStructure()
        unfoldAll(in: view)
        self.language = nil
    }

    func isCollapsed(line: Int) -> Bool { collapsed[line] != nil }

    func collapsedHeader(atBodyStart offset: Int) -> Int? {
        headersByBodyStart[offset]
    }

    func header(containing line: Int) -> Int? {
        if regions[line] != nil { return line }
        return regions.values.filter { $0.startLine < line && line <= $0.endLine }.map(\.startLine).max()
    }

    func toggle(_ line: Int, in view: NSTextView, unfoldingOnly: Bool = false) {
        var next = collapsed
        if next.removeValue(forKey: line) == nil, !unfoldingOnly, hasCurrentStructure, let region = regions[line] {
            next[line] = body(of: region, in: view.string as NSString)
        }
        install(next, in: view)
    }

    func collapseAll(in view: NSTextView) {
        guard hasCurrentStructure else { return }
        let source = view.string as NSString
        install(regions.mapValues { body(of: $0, in: source) }, in: view)
    }

    func unfold(intersecting ranges: [NSRange], in view: NSTextView, includingBoundary: Bool = false) {
        guard !hidden.isEmpty else { return }
        let candidates = includingBoundary ? ranges : ranges.filter { touchesHidden($0) }
        guard !candidates.isEmpty else { return }
        let next = collapsed.filter { _, body in
            !candidates.contains {
                if includingBoundary {
                    return $0.location <= NSMaxRange(body) && NSMaxRange($0) >= body.location
                }
                return intersects(body, $0)
            }
        }
        replaceCollapsed(next, in: view)
    }

    func unfoldAll(in view: NSTextView) { replaceCollapsed([:], in: view) }

    func touchesHidden(_ range: NSRange) -> Bool {
        let index = firstHidden(endingAfter: range.location)
        return index < hidden.count && intersects(hidden[index], range)
    }

    func visibleParts(of range: NSRange) -> [NSRange] {
        var start = range.location
        let end = NSMaxRange(range)
        var result: [NSRange] = []
        for body in hidden[firstHidden(endingAfter: start)...] {
            guard body.location < end else { break }
            if body.location > start { result.append(NSRange(location: start, length: body.location - start)) }
            start = NSMaxRange(body)
            if start >= end { return result }
        }
        if start < end { result.append(NSRange(location: start, length: end - start)) }
        return result
    }

    func invalidateStructure() {
        revision = nil
        regions = [:]
    }

    func rebase(through edits: [EditorTextEdit], in view: NSTextView) {
        guard !edits.isEmpty else { return }
        // Keep the gutter's fold indicators until the next snapshot is ready.
        // Pending regions are used for drawing only, not for collapsing text.
        revision = nil
        guard !collapsed.isEmpty else { return }
        let source = view.string as NSString
        var moved: [Int: NSRange] = [:]
        for (line, body) in collapsed {
            var delta = 0
            var touched = false
            for edit in edits {
                if NSMaxRange(edit.range) < body.location {
                    delta += edit.newText.utf16.count - edit.range.length
                } else if edit.range.location <= NSMaxRange(body) {
                    touched = true
                    break
                }
            }
            if !touched, body.location + delta >= 0, NSMaxRange(body) + delta <= source.length {
                moved[line] = NSRange(location: body.location + delta, length: body.length)
            }
        }
        // AppKit has already shifted the old glyph stream with the edit.
        collapsed = moved
        rebuildHidden()
    }

    func layoutManager(_ manager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties: UnsafePointer<NSLayoutManager.GlyphProperty>,
                       characterIndexes: UnsafePointer<Int>, font: NSFont, forGlyphRange glyphRange: NSRange) -> Int {
        guard glyphRange.length > 0, !hidden.isEmpty else { return 0 }
        var index = firstHidden(endingAfter: characterIndexes[0])
        guard index < hidden.count, hidden[index].location <= characterIndexes[glyphRange.length - 1] else { return 0 }
        var updated = Array(UnsafeBufferPointer(start: properties, count: glyphRange.length))
        for glyph in updated.indices {
            let offset = characterIndexes[glyph]
            while index < hidden.count, NSMaxRange(hidden[index]) <= offset { index += 1 }
            if index == hidden.count { break }
            if offset >= hidden[index].location { updated[glyph] = .null }
        }
        manager.setGlyphs(glyphs, properties: updated, characterIndexes: characterIndexes, font: font, forGlyphRange: glyphRange)
        return glyphRange.length
    }

    private func body(of region: FoldRegion, in source: NSString) -> NSRange {
        let header = source.lineRange(for: NSRange(location: region.startUTF16, length: 0))
        let start = NSMaxRange(header)
        return NSRange(location: start, length: max(0, region.endUTF16 - start))
    }

    private func install(_ next: [Int: NSRange], in view: NSTextView) {
        let selection = view.selectedRange()
        if let body = next.values.filter({ intersects($0, selection) }).min(by: { $0.location < $1.location }),
           body.location > 0 {
            let text = view.string as NSString
            var end = 0
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: body.location - 1, length: 0))
            view.setSelectedRange(NSRange(location: end, length: 0))
        }
        replaceCollapsed(next, in: view)
    }

    private func replaceCollapsed(_ next: [Int: NSRange], in view: NSTextView) {
        guard next != collapsed else { return }
        let former = hidden
        collapsed = next
        rebuildHidden()
        guard let layout = view.layoutManager, let length = view.textStorage?.length else { return }
        // Only glyph runs whose visibility changed need regeneration.
        let oldCoverage = former.reduce(into: IndexSet()) { $0.insert(integersIn: $1.location..<NSMaxRange($1)) }
        let newCoverage = hidden.reduce(into: IndexSet()) { $0.insert(integersIn: $1.location..<NSMaxRange($1)) }
        for interval in oldCoverage.symmetricDifference(newCoverage).rangeView {
            let start = min(length, interval.lowerBound)
            let end = min(length, interval.upperBound)
            guard start < end else { continue }
            let change = NSRange(location: start, length: end - start)
            layout.invalidateGlyphs(forCharacterRange: change, changeInLength: 0, actualCharacterRange: nil)
            layout.invalidateLayout(forCharacterRange: change, actualCharacterRange: nil)
        }
        view.setNeedsDisplay(view.visibleRect)
    }

    private func rebuildHidden() {
        hidden = []
        headersByBodyStart = Dictionary(collapsed.map { ($0.value.location, $0.key) }, uniquingKeysWith: min)
        for range in collapsed.values.sorted(by: { $0.location < $1.location }) where range.length > 0 {
            if let last = hidden.last, NSMaxRange(last) >= range.location {
                hidden[hidden.count - 1] = NSUnionRange(last, range)
            } else {
                hidden.append(range)
            }
        }
    }

    private func firstHidden(endingAfter offset: Int) -> Int {
        var lower = 0
        var upper = hidden.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(hidden[middle]) <= offset { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private func intersects(_ body: NSRange, _ selection: NSRange) -> Bool {
        selection.length == 0 ? NSLocationInRange(selection.location, body)
            : NSIntersectionRange(body, selection).length > 0
    }
}

extension EditorViewController {
    func refreshFolds() {
        guard aidEnabled(.codeFolding), let presentation = documentPresentation, !presentation.hasPendingText else { return }
        let document = presentation.document
        paneFolds.discardStaleLanguage(document, in: textView)
        guard let regions = presentation.syntax.availableFoldRegions(for: document, tabWidth: textSettings.tabWidth) else { return }
        let indicatorsChanged = paneFolds.refresh(regions, document: document, tabWidth: textSettings.tabWidth, in: textView)
        lineNumbers?.showsFolds = !paneFolds.regions.isEmpty
        if indicatorsChanged { lineNumbers?.needsDisplay = true }
    }

    func toggleFold(at line: Int? = nil, unfoldingOnly: Bool = false) {
        guard aidEnabled(.codeFolding), (textView as? EditorTextView)?.isComposing != true else { return }
        let cursorLine = coordinates().uiLine(atUTF16Offset: selectedUTF16Range.location)
        guard let header = line ?? paneFolds.header(containing: cursorLine) else { return }
        exitMultiEdit()
        paneFolds.toggle(header, in: textView, unfoldingOnly: unfoldingOnly)
        foldLayoutChanged()
    }

    func setAllFolds(collapsed: Bool) {
        guard aidEnabled(.codeFolding), (textView as? EditorTextView)?.isComposing != true else { return }
        exitMultiEdit()
        if collapsed { paneFolds.collapseAll(in: textView) } else { paneFolds.unfoldAll(in: textView) }
        foldLayoutChanged()
    }

    func revealFold(for range: NSRange) {
        guard paneFolds.touchesHidden(range) else { return }
        paneFolds.unfold(intersecting: [range], in: textView)
        foldLayoutChanged()
    }

    func foldLayoutChanged() {
        lineNumbers?.needsDisplay = true
        updateOverviewScroll()
        stickyOffset = nil
        bracketViewport = nil
        bracketCaret = nil
        updateSyntaxViewport()
        scheduleScrollHighlight()
        scheduleOccurrenceHighlight()
    }
}
