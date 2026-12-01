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

    func prepareViewportAidsForEdit(at offset: Int?) {
        clearOccurrenceHighlight()
        lineNumbers?.captureEditBand(at: offset)
    }

    func rebaseBracketDecorations(through edits: [SyntaxEdit]) {
        guard !edits.isEmpty, !bracketTokens.isEmpty || bracketPair != nil else { return }
        // TextKit already shifted its temporary attributes as it processed
        // these replacements. Keep their bookkeeping in the same coordinates.
        func preserved(_ range: NSRange) -> NSRange? {
            var range = range
            for edit in edits {
                if NSMaxRange(range) <= edit.oldRange.location { continue }
                guard range.location >= NSMaxRange(edit.oldRange) else { return nil }
                range.location += edit.newRange.length - edit.oldRange.length
            }
            return range
        }
        bracketTokens = bracketTokens.compactMap { token in
            preserved(token.range).map { BracketTokenSpan(range: $0, depth: token.depth) }
        }
        // A batched edit can discard temporary attributes on the untouched
        // text between its replacements. Restore only missing bracket colors.
        if edits.count > 1, let layout = textView.layoutManager {
            let colors = Theme.bracketColors
            for token in bracketTokens where layout.temporaryAttribute(
                .foregroundColor, atCharacterIndex: token.range.location, effectiveRange: nil) == nil {
                layout.addTemporaryAttribute(.foregroundColor, value: colors[token.depth % colors.count],
                                             forCharacterRange: token.range)
            }
        }
        guard let pair = bracketPair else { return }
        let opening = preserved(pair.opening)
        let closing = preserved(pair.closing)
        if let opening, let closing {
            bracketPair = BracketPairMatch(opening: opening, closing: closing)
            if edits.count > 1, let layout = textView.layoutManager {
                let color = (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.13)
                for range in [opening, closing] where layout.temporaryAttribute(
                    .backgroundColor, atCharacterIndex: range.location, effectiveRange: nil) == nil {
                    layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
                }
            }
            (textView as? EditorTextView)?.activeBrackets = [opening, closing]
        } else {
            for range in [opening, closing].compactMap({ $0 }) {
                textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            }
            bracketPair = nil
            (textView as? EditorTextView)?.activeBrackets = []
        }
    }

    func resetViewportAids() {
        overviewWork?.cancel()
        overviewWork = nil
        overviewFind = nil
        clearLineChanges()
        resetSyntaxViewportAids()
    }

    func resetSyntaxViewportAids() {
        clearBracketViewport()
        clearBracketPair()
        removeStickyOverlay()
        stickyOffset = nil
        lineNumbers?.showsFolds = false
    }

    func syntaxViewportChanged() {
        guard isViewLoaded else { return }
        refreshFolds()
        stickyOffset = nil
        bracketViewport = nil
        bracketCaret = nil
        updateSyntaxViewport()
    }

    func fontSizeDidChangeForViewportAids() {
        if let stickyOverlay {
            setStickyHeaders(stickyOverlay.headers, viewportHeight: scrollView.contentView.bounds.height)
        }
        clearBracketViewport()
        clearBracketPair()
        syntaxViewportChanged()
        updateOverviewScroll()
        scheduleScrollHighlight()
    }

    func updateSyntaxViewport(_ visible: NSRange? = nil) {
        let sticky = aidEnabled(.stickyScroll)
        let brackets = aidEnabled(.bracketColorization)
        if !sticky { removeStickyOverlay() }
        if !brackets { clearBracketViewport(); clearBracketPair() }
        guard (sticky || brackets), let presentation = documentPresentation, !presentation.hasPendingText,
              (textView as? EditorTextView)?.isComposing != true else { return }
        let range = visible ?? visibleCharacters()
        let viewportHeight = scrollView.contentView.bounds.height
        if sticky {
            if presentation.storage.length == 0 || range?.location == 0 ||
                scrollView.documentVisibleRect.minY <= textView.textContainerOrigin.y {
                removeStickyOverlay()
                stickyOffset = 0
            } else if let offset = range?.location, stickyOffset != offset || stickyViewportHeight != viewportHeight,
                      let headers = presentation.syntax.readyStickyHeaders(for: presentation.document, at: offset) {
                stickyOffset = offset
                stickyViewportHeight = viewportHeight
                setStickyHeaders(headers, viewportHeight: viewportHeight)
            }
        }
        if brackets, !presentation.syntax.isAwaitingTreeSitter(for: presentation.document) {
            if let range, range != bracketViewport {
                bracketViewport = range
                let parts = paneFolds.hasHiddenText ? paneFolds.visibleParts(of: range) : [range]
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
              !isTypingInsertion, (textView as? EditorTextView)?.isComposing != true,
              !presentation.syntax.isAwaitingTreeSitter(for: presentation.document) else { return }
        let selection = selectedUTF16Range
        let caret = selection.length == 0 ? selection.location : -1
        if caret < 0 { clearBracketPair(); return }
        guard bracketCaret != caret else { return }
        bracketCaret = caret
        paintBracketPair(presentation.syntax.bracketPair(for: presentation.document, at: caret))
    }

    func clearBracketPair() {
        paintBracketPair(nil)
        bracketCaret = nil
    }

    private func paintBracketPair(_ pair: BracketPairMatch?) {
        guard pair != bracketPair else { return }
        let old = bracketPair.map { [$0.opening, $0.closing] } ?? []
        let new = pair.map { [$0.opening, $0.closing] } ?? []
        if let layout = textView.layoutManager, let length = textView.textStorage?.length {
            for range in old where NSMaxRange(range) <= length && !new.contains(range) {
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            }
            let color = (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.13)
            for range in new where !old.contains(range) {
                layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }
        bracketPair = pair
        (textView as? EditorTextView)?.activeBrackets = new
    }

    private func setStickyHeaders(_ candidates: [StickyScopeHeader], viewportHeight: CGFloat) {
        guard !candidates.isEmpty, let gutter = lineNumbers else { removeStickyOverlay(); return }
        let rowHeight = Theme.editorLineHeight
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
        let height = rowHeight * CGFloat(headers.count)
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

    package func clearLineChanges(refreshOverview: Bool = true) {
        lineChangeRevision = nil
        guard lineNumbers?.lineChanges.isEmpty == false else { return }
        lineNumbers?.lineChanges = []
        if refreshOverview { rebuildOverview() }
    }

    func scheduleOverviewRebuild() {
        overviewWork?.cancel()
        guard overviewBar != nil else { overviewWork = nil; return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.overviewWork = nil
            if let find = self.overviewFind {
                _ = self.countOverviewFind(find.query, caseSensitive: find.caseSensitive, regex: find.regex)
            } else {
                self.rebuildOverview()
            }
        }
        overviewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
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

    func updateOverviewScroll(_ visible: NSRange? = nil) {
        guard let overviewBar, let documentPresentation else { return }
        guard let range = visible ?? visibleCharacters() else {
            if documentPresentation.storage.length == 0 { overviewBar.viewport = 0...1 }
            return
        }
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
        layoutAroundNavigationTarget(offset)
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
        overviewFindPosition(query, caseSensitive: caseSensitive, regex: regex).total
    }

    package func overviewFindPosition(_ query: String, caseSensitive: Bool, regex: Bool) -> (current: Int, total: Int) {
        guard !query.isEmpty else {
            clearOverviewFind()
            return (0, 0)
        }
        let count = overviewBar?.pixelCount ?? 0
        let map = count > 0 ? coordinates() : nil
        var bins = [UInt8](repeating: 0, count: count)
        let source = boundDocument?.content ?? textView.string
        let text = source as NSString
        let selection = selectedUTF16Range
        var current = 0
        var matches = 0
        func mark(_ range: NSRange) {
            matches += 1
            if range == selection { current = matches }
            if let map {
                let line = map.uiLine(atUTF16Offset: range.location)
                bins[EditorOverviewBarView.bin(for: line, lineCount: map.lineCount, count: count)] = EditorOverviewBarView.find
            }
        }
        if regex {
            let pattern = try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : .caseInsensitive)
            pattern?.enumerateMatches(in: source, range: NSRange(location: 0, length: text.length)) { match, _, _ in
                if let match { mark(match.range) }
            }
        } else {
            enumerateLiteralFindMatches(query, in: text, caseSensitive: caseSensitive) { range in
                mark(range)
                return true
            }
        }
        if overviewBar != nil, boundDocument != nil {
            overviewFind = .init(query: query, caseSensitive: caseSensitive, regex: regex, markedBins: bins)
            rebuildOverview()
        } else {
            clearOverviewFind()
        }
        return (current, matches)
    }
}
