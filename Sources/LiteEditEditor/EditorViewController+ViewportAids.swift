import AppKit
import LiteEditCore
import LiteEditSyntax

struct OverviewFind {
    let query: String
    let caseSensitive: Bool
    let regex: Bool
    var markedBins: [UInt8] = []
}

extension EditorViewController {
    package func aidEnabled(_ aid: ViewportAid) -> Bool {
        enabledViewportAids.contains(aid)
    }

    func configureViewportAids() {
        if let settings {
            enabledViewportAids = Set(ViewportAid.allCases.filter(settings.isViewportAidEnabled))
        }
        if boundDocument != nil, aidEnabled(.overviewBar) {
            if overviewBar == nil, let scrollTrailing {
                let bar = EditorOverviewBarView(frame: .zero)
                overviewBar = bar
                bar.translatesAutoresizingMaskIntoConstraints = false
                bar.palette = themePalette
                bar.onGeometryChange = { [weak self] in self?.resizeOverview() }
                bar.onScrub = { [weak self] ratio in self?.scrubOverview(to: ratio) }
                view.addSubview(bar, positioned: .below, relativeTo: stickyOverlay)
                scrollTrailing.constant = -12
                NSLayoutConstraint.activate([
                    bar.topAnchor.constraint(equalTo: view.topAnchor),
                    bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                    bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    bar.widthAnchor.constraint(equalToConstant: 12),
                ])
            }
        } else {
            overviewBar?.removeFromSuperview()
            overviewBar = nil
            scrollTrailing?.constant = 0
            overviewFind?.markedBins = []
        }
        if !aidEnabled(.gitGutterBars) { clearLineChanges() }
        if !aidEnabled(.codeFolding) {
            paneFolds.unfoldAll(in: textView)
            lineNumbers?.showsFolds = false
        }
        configureWhitespace()
        rebuildOverview()
        syntaxViewportChanged()
    }

    func prepareViewportAidsForEdit() {
        clearOccurrenceHighlight()
        if !bracketTokens.isEmpty { clearBracketViewport() }
        if bracketPair != nil { clearBracketPair() }
    }

    func resetViewportAids() {
        overviewFind = nil
        clearLineChanges()
        clearBracketViewport()
        clearBracketPair()
        removeStickyOverlay()
        stickyOffset = nil
    }

    func syntaxViewportChanged() {
        guard isViewLoaded else { return }
        refreshFolds()
        stickyOffset = nil
        bracketViewport = nil
        bracketCaret = nil
        updateSyntaxViewport()
    }

    func updateSyntaxViewport(_ visible: NSRange? = nil) {
        let sticky = aidEnabled(.stickyScroll)
        let brackets = aidEnabled(.bracketColorization)
        if !sticky { removeStickyOverlay() }
        if !brackets { clearBracketViewport(); clearBracketPair() }
        guard (sticky || brackets), let presentation = documentPresentation, !presentation.hasPendingText,
              (textView as? EditorTextView)?.isComposing != true else { return }
        // Also clear the previous revision while the worker is parsing.
        let range = visible ?? visibleCharacters()
        let viewportHeight = scrollView.contentView.bounds.height
        if sticky && (stickyOffset != range?.location || range == nil || stickyViewportHeight != viewportHeight) {
            stickyOffset = range?.location
            stickyViewportHeight = viewportHeight
            let headers = range.map { presentation.syntax.stickyHeaders(for: presentation.document, at: $0.location) } ?? []
            setStickyHeaders(headers, viewportHeight: viewportHeight)
        }
        if brackets {
            if range != bracketViewport {
                bracketViewport = range
                let parts = range.map { paneFolds.hasHiddenText ? paneFolds.visibleParts(of: $0) : [$0] } ?? []
                let tokens = parts.compactMap(bracketRange).flatMap {
                    presentation.syntax.bracketTokens(for: presentation.document, in: $0)
                }
                paintBracketTokens(tokens)
            }
            updateBracketCaret()
        }
    }

    private func bracketRange(_ range: NSRange) -> NSRange? {
        guard range.length <= 12_000 else { return nil }
        let map = coordinates()
        var lower = range.location
        var upper = NSMaxRange(range)
        if let first = map.lineRange(forOneBasedLine: map.uiLine(atUTF16Offset: lower)), first.length > 12_000 {
            lower = NSMaxRange(first)
        }
        if let last = map.lineRange(forOneBasedLine: map.uiLine(atUTF16Offset: upper - 1)), last.length > 12_000 {
            upper = last.location
        }
        return lower < upper ? NSRange(location: lower, length: upper - lower) : nil
    }

    private func paintBracketTokens(_ tokens: [BracketTokenSpan]) {
        guard !bracketTokens.isEmpty || !tokens.isEmpty, let layout = textView.layoutManager,
              let length = textView.textStorage?.length else { return }
        let colors = Theme.bracketColors
        var old = 0
        var new = 0
        // Both lists are in document order. Keep attributes on the overlapping
        // portion when only a few rows enter or leave the viewport.
        while old < bracketTokens.count || new < tokens.count {
            if new == tokens.count || (old < bracketTokens.count && bracketTokens[old].range.location < tokens[new].range.location) {
                let range = bracketTokens[old].range
                if NSMaxRange(range) <= length { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range) }
                old += 1
            } else {
                let token = tokens[new]
                let sameLocation = old < bracketTokens.count && bracketTokens[old].range.location == token.range.location
                if !sameLocation || bracketTokens[old].depth != token.depth {
                    layout.addTemporaryAttribute(.foregroundColor, value: colors[token.depth % colors.count],
                                                 forCharacterRange: token.range)
                }
                if sameLocation { old += 1 }
                new += 1
            }
        }
        bracketTokens = tokens
    }

    private func clearBracketViewport() {
        paintBracketTokens([])
        bracketViewport = nil
    }

    func updateBracketCaret() {
        guard aidEnabled(.bracketColorization), let presentation = documentPresentation, !presentation.hasPendingText,
              (textView as? EditorTextView)?.isComposing != true else { return }
        let selection = selectedUTF16Range
        let caret = selection.length == 0 ? selection.location : -1
        guard bracketCaret != caret else { return }
        let match = presentation.syntax.bracketPair(for: presentation.document, at: caret)
        if match != bracketPair { clearBracketPair() }
        bracketCaret = caret
        guard let match, match != bracketPair, let layout = textView.layoutManager else { return }
        bracketPair = match
        for range in [match.opening, match.closing] {
            layout.addTemporaryAttribute(.backgroundColor, value: (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.13),
                                         forCharacterRange: range)
        }
        (textView as? EditorTextView)?.activeBrackets = [match.opening, match.closing]
    }

    func clearBracketPair() {
        if let pair = bracketPair, let layout = textView.layoutManager, let length = textView.textStorage?.length {
            for range in [pair.opening, pair.closing] where NSMaxRange(range) <= length {
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            }
        }
        if bracketPair != nil { (textView as? EditorTextView)?.activeBrackets = [] }
        bracketPair = nil
        bracketCaret = nil
    }

    private func setStickyHeaders(_ candidates: [StickyScopeHeader], viewportHeight: CGFloat) {
        guard !candidates.isEmpty, let gutter = lineNumbers else { removeStickyOverlay(); return }
        let rowHeight = ceil(textView.layoutManager?.defaultLineHeight(for: Theme.editorFont) ?? 17)
        // The innermost scopes take priority when a split barely fits a few
        // lines. Always reserve enough clip height for one full line of code.
        let capacity = max(0, Int((viewportHeight - rowHeight) / rowHeight))
        let headers = Array(candidates.suffix(capacity))
        guard !headers.isEmpty else { removeStickyOverlay(); return }
        if stickyOverlay == nil {
            let overlay = StickyScrollOverlayView(frame: .zero)
            overlay.translatesAutoresizingMaskIntoConstraints = false
            overlay.palette = themePalette
            overlay.onJump = { [weak self] offset in
                guard let self else { return }
                if let jump = self.onScopeJump { jump(offset) }
                else { self.jumpToScope(at: offset) }
            }
            stickyOverlay = overlay
            view.addSubview(overlay, positioned: .above, relativeTo: nil)
            let height = overlay.heightAnchor.constraint(equalToConstant: 0)
            stickyHeight = height
            NSLayoutConstraint.activate([
                height, overlay.topAnchor.constraint(equalTo: view.topAnchor),
                overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            ])
        }
        guard let overlay = stickyOverlay else { return }
        if overlay.headers != headers { overlay.headers = headers }
        if overlay.gutterWidth != gutter.requestedWidth { overlay.gutterWidth = gutter.requestedWidth }
        overlay.rowHeight = rowHeight
        let height = overlay.rowHeight * CGFloat(headers.count)
        if stickyHeight?.constant != height {
            stickyHeight?.constant = height
            notifyViewportOcclusionChanged()
        }
    }

    private func removeStickyOverlay() {
        guard let stickyOverlay else { return }
        stickyOverlay.removeFromSuperview()
        self.stickyOverlay = nil
        stickyHeight = nil
        notifyViewportOcclusionChanged()
    }

    package func jumpToScope(at offset: Int) {
        restoreNavigationOffset(offset)
    }

    package func setLineChanges(_ markers: [LineChangeMarker], for id: DocumentID, revision: Int) {
        guard let document = boundDocument, document.id == id, document.revision == revision,
              !document.isModified, aidEnabled(.gitGutterBars) else { return }
        lineChangeRevision = revision
        if lineNumbers?.lineChanges != markers {
            lineNumbers?.lineChanges = markers
            rebuildOverview()
        }
    }

    package func clearLineChanges() {
        lineChangeRevision = nil
        guard lineNumbers?.lineChanges.isEmpty == false else { return }
        lineNumbers?.lineChanges = []
        rebuildOverview()
    }

    func rebuildOverview() {
        guard let overviewBar, let document = boundDocument else { return }
        let count = overviewBar.pixelCount
        let lineCount = coordinates().lineCount
        var bins = EditorOverviewBarView.bins(count: count, lineCount: lineCount,
                                             changes: lineNumbers?.lineChanges ?? [],
                                             diagnostics: lineNumbers?.diagnosticSeverities ?? [:])
        if !document.content.isEmpty, let marks = overviewFind?.markedBins, marks.count == count {
            for i in bins.indices { bins[i] |= marks[i] }
        }
        overviewBar.ticks = bins
        updateOverviewCursor()
        updateOverviewScroll()
    }

    func updateOverviewScroll() {
        guard let overviewBar, let documentPresentation, let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        let origin = textView.textContainerOrigin
        let rect = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        guard glyphs.length > 0 else {
            if documentPresentation.storage.length == 0 { overviewBar.viewport = 0...1 }
            return
        }
        let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let map = coordinates()
        let first = overviewRatio(at: range.location, in: map)
        let last = overviewRatio(at: NSMaxRange(range), in: map)
        overviewBar.viewport = first...max(first, last)
    }

    func updateOverviewCursor() {
        guard let overviewBar, boundDocument != nil else { return }
        let map = coordinates()
        let line = map.uiLine(atUTF16Offset: navigationOffset)
        overviewBar.cursorRatio = CGFloat(line - 1) / CGFloat(map.lineCount)
    }

    private func overviewRatio(at offset: Int, in map: TextCoordinateMap) -> CGFloat {
        let line = map.uiLine(atUTF16Offset: offset)
        guard let range = map.lineRange(forOneBasedLine: line) else { return 0 }
        let portion = CGFloat(offset - range.location) / CGFloat(max(1, range.length))
        return (CGFloat(line - 1) + portion) / CGFloat(map.lineCount)
    }

    func scrubOverview(to ratio: CGFloat) {
        guard let input = textView as? EditorTextView else { return }
        let map = coordinates()
        let position = max(0, min(1, ratio)) * CGFloat(map.lineCount)
        let line = min(map.lineCount, 1 + Int(position))
        guard let range = map.lineRange(forOneBasedLine: line) else { return }
        let offset = range.location + min(max(0, range.length - 1), Int((position - CGFloat(line - 1)) * CGFloat(range.length)))
        guard let rect = input.anchorRect(atUTF16Offset: offset) else { return }
        let height = scrollView.contentView.bounds.height
        scrollOverview(toY: max(0, min(rect.midY - height / 2, textView.frame.height - height)))
        updateOverviewScroll()
    }

    private func scrollOverview(toY y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    private func resizeOverview() {
        guard let overviewBar, overviewBar.ticks.count != overviewBar.pixelCount else { return }
        if let request = overviewFind {
            _ = countOverviewFind(request.query, caseSensitive: request.caseSensitive, regex: request.regex)
        } else {
            rebuildOverview()
        }
    }

    package func clearOverviewFind() {
        guard overviewFind != nil else { return }
        overviewFind = nil
        rebuildOverview()
    }

    package func countOverviewFind(_ query: String, caseSensitive: Bool, regex: Bool) -> Int {
        guard let bar = overviewBar, !query.isEmpty, let document = boundDocument else {
            clearOverviewFind()
            return matchCount(query, caseSensitive: caseSensitive, regex: regex)
        }
        let count = bar.pixelCount
        let map = coordinates()
        var bins = [UInt8](repeating: 0, count: count)
        let text = document.content as NSString
        var matches = 0
        func mark(_ range: NSRange) {
            matches += 1
            if count > 0 {
                let line = map.uiLine(atUTF16Offset: range.location)
                bins[EditorOverviewBarView.bin(for: line, lineCount: map.lineCount, count: count)] = EditorOverviewBarView.find
            }
        }
        if regex {
            let pattern = try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : .caseInsensitive)
            pattern?.enumerateMatches(in: document.content, range: NSRange(location: 0, length: text.length)) { match, _, _ in
                if let match { mark(match.range) }
            }
        } else {
            var start = 0
            while start < text.length {
                let range = text.range(of: query, options: caseSensitive ? [] : .caseInsensitive,
                                       range: NSRange(location: start, length: text.length - start))
                guard range.location != NSNotFound, range.length > 0 else { break }
                mark(range)
                start = NSMaxRange(range)
            }
        }
        overviewFind = .init(query: query, caseSensitive: caseSensitive, regex: regex, markedBins: bins)
        rebuildOverview()
        return matches
    }
}
