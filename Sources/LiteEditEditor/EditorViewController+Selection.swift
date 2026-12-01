import AppKit
import LiteEditCore

extension EditorViewController {
    static let selectionLimit = 1_024

    func setEditingSelections(_ ranges: [NSRange], primary: NSRange) {
        guard !ranges.isEmpty else { return }
        for range in ranges { revealFold(for: range) }
        multiEditCursors = ranges.count > 1 ? ranges : []
        if !multiEditCursors.isEmpty { dismissInlinePrediction() }
        primaryMultiSelection = ranges.count > 1 ? primary : nil
        isInstallingEditingSelections = true
        defer { isInstallingEditingSelections = false }
        if ranges.allSatisfy({ $0.length == 0 }) {
            textView.setSelectedRange(primary)
        } else {
            textView.setSelectedRanges(ranges.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
        }
        nativeEditingSelections = textView.selectedRanges.map(\.rangeValue)
        let native = Set(nativeEditingSelections)
        (textView as? EditorTextView)?.secondaryCarets = ranges.filter { $0.length == 0 && !native.contains($0) }
    }

    func discardEditingSelections() {
        multiEditCursors.removeAll(keepingCapacity: true)
        primaryMultiSelection = nil
        nativeEditingSelections.removeAll(keepingCapacity: true)
        occurrenceSelections.removeAll(keepingCapacity: true)
        columnCaretX = nil
        (textView as? EditorTextView)?.secondaryCarets = []
    }

    func addNextOccurrence(skipping: Bool = false) {
        guard acceptsEditorCommands else { return }
        let text = textView.string as NSString
        var matches = occurrenceSelections
        if matches.isEmpty {
            let selection = primaryMultiSelection ?? selectedUTF16Range
            if selection.length == 0 {
                guard let word = Self.identifier(at: selection.location, in: text) else { return }
                setEditingSelections([word], primary: word)
                occurrenceSelections = [word]
                occurrenceUsesWordBoundaries = true
                return
            }
            matches = [selection]
            occurrenceUsesWordBoundaries = false
        }
        guard let current = matches.last, current.length > 0, current.length <= 4_096,
              skipping || matches.count < Self.selectionLimit else { return }
        let needle = text.substring(with: current)
        let start = NSMaxRange(current)
        let windows = [NSRange(location: start, length: text.length - start), NSRange(location: 0, length: current.location)]
        if skipping { matches.removeLast() }
        let selected = matches.reduce(into: IndexSet()) { $0.insert(integersIn: $1.location..<NSMaxRange($1)) }
        for window in windows {
            var found: NSRange?
            Self.enumerateOccurrences(of: needle, in: text, range: window, wholeWord: occurrenceUsesWordBoundaries) { candidate in
                guard !selected.intersects(integersIn: candidate.location..<NSMaxRange(candidate)) else { return true }
                found = candidate
                return false
            }
            if let found {
                matches.append(found)
                setEditingSelections(matches.sorted { $0.location < $1.location }, primary: matches[0])
                occurrenceSelections = matches
                revealRange(found)
                return
            }
        }
    }

    func duplicateSelectionOrLine(actionName: String) {
        guard acceptsEditorCommands, let document = boundDocument else { return }
        let text = textView.string as NSString
        let ranges = multiEditCursors.isEmpty ? [selectedUTF16Range] : multiEditCursors
        let primary = primaryMultiSelection ?? selectedUTF16Range
        struct CopyTarget {
            let source: NSRange
            let destination: NSRange
        }
        struct Insertion {
            var text = ""
            var selections: [CopyTarget] = []
        }
        var insertions: [Int: Insertion] = [:]
        var lineCopies: [NSRange: Int] = [:]
        for range in ranges {
            let line = range.length == 0 ? text.lineRange(for: range) : range
            let position = NSMaxRange(line)
            var insertion = insertions[position] ?? Insertion()
            let destination: NSRange
            if range.length > 0 {
                destination = NSRange(location: insertion.text.utf16.count, length: range.length)
                insertion.text += text.substring(with: range)
            } else {
                let lineStart: Int
                if let existing = lineCopies[line] {
                    lineStart = existing
                } else {
                    let body = text.substring(with: line)
                    if body.last?.isNewline != true {
                        insertion.text += preferredLineEnding(in: text, at: line.location)
                    }
                    lineStart = insertion.text.utf16.count
                    lineCopies[line] = lineStart
                    insertion.text += body
                }
                destination = NSRange(location: lineStart + range.location - line.location, length: 0)
            }
            insertion.selections.append(CopyTarget(source: range, destination: destination))
            insertions[position] = insertion
        }

        let edits = insertions.keys.sorted().compactMap { offset in
            insertions[offset].map { EditorTextEdit(range: NSRange(location: offset, length: 0), newText: $0.text) }
        }
        guard !edits.isEmpty, applyTextEdits(edits, to: document.id, revision: document.revision, actionName: actionName) else { return }
        var delta = 0
        var selections: [NSRange] = []
        var newPrimary: NSRange?
        for edit in edits {
            let position = edit.range.location
            guard let insertion = insertions[position] else { continue }
            for target in insertion.selections {
                let selection = NSRange(location: position + delta + target.destination.location,
                                        length: target.destination.length)
                if target.source == primary { newPrimary = selection }
                selections.append(selection)
            }
            delta += insertion.text.utf16.count
        }
        if let first = selections.first {
            let sorted = selections.sorted { $0.location < $1.location }
            setEditingSelections(sorted, primary: newPrimary ?? first)
            revealRange(newPrimary ?? first)
        }
    }

    func preferredLineEnding(in text: NSString, at start: Int) -> String {
        if let lineEnding = effectiveLineEnding { return lineEnding }
        if start > 0 {
            return text.substring(with: TextCoordinateMap.composedCharacterRange(at: start - 1, in: text))
        }
        return "\n"
    }

    func addCursor(direction: Int) {
        guard acceptsEditorCommands else { return }
        let ranges = multiEditCursors.isEmpty ? [selectedUTF16Range] : multiEditCursors
        guard ranges.count < Self.selectionLimit else { return }
        let map = coordinates()
        let primary = primaryMultiSelection ?? selectedUTF16Range
        guard let edge = direction < 0 ? ranges.first : ranges.last,
              let line = map.lineRange(forOneBasedLine: map.uiLine(atUTF16Offset: edge.location) + direction) else { return }
        let text = textView.string as NSString
        var end = line.location
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: line.location, length: 0))
        revealFold(for: NSRange(location: line.location, length: 0))
        let offset: Int
        if line.location < end, let input = textView as? EditorTextView,
           let layout = input.layoutManager, let container = input.textContainer,
           let primaryRect = input.anchorRect(atUTF16Offset: primary.location) {
            let x = columnCaretX ?? (primaryRect.minX - input.textContainerOrigin.x)
            columnCaretX = x
            let glyph = layout.glyphIndexForCharacter(at: line.location)
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let hit = layout.characterIndex(for: NSPoint(x: x, y: fragment.midY), in: container,
                                            fractionOfDistanceBetweenInsertionPoints: nil)
            offset = max(line.location, min(hit, end))
        } else {
            offset = line.location
        }
        let next = NSRange(location: TextCoordinateMap.clampToCharacterBoundary(offset, in: text), length: 0)
        setEditingSelections((ranges + [next]).sorted { $0.location < $1.location }, primary: primary)
        revealRange(next)
    }

    func selectColumn(from anchor: NSPoint, to point: NSPoint) {
        guard acceptsEditorCommands, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let y = min(anchor.y, point.y)
        // Dragging with autoscroll can span the whole buffer. Selection
        // already stops at selectionLimit rows, so lay out at most a band
        // around those first rows even if the mouse keeps scrolling.
        let maxHeight = CGFloat(Self.selectionLimit + 1) * layout.defaultLineHeight(for: Theme.editorFont) * 2
        let height = min(maxHeight, max(1, abs(anchor.y - point.y) + 1))
        let rect = NSRect(x: 0, y: y, width: max(1, max(anchor.x, point.x) + 1), height: height)
        layout.ensureLayout(forBoundingRect: rect, in: container)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        let text = textView.string as NSString
        var selections: [NSRange] = []
        var primary: NSRange?
        layout.enumerateLineFragments(forGlyphRange: glyphs) { line, used, _, glyphRange, stop in
            let fragment = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            guard line.height > 0, !self.paneFolds.touchesHidden(NSRange(location: fragment.location, length: 0)) else { return }
            let physical = text.lineRange(for: NSRange(location: fragment.location, length: 0))
            let characters = NSIntersectionRange(fragment, physical)
            let left = min(anchor.x, point.x)
            let right = max(anchor.x, point.x)
            func offset(_ x: CGFloat) -> Int {
                if x >= used.maxX {
                    var end = NSMaxRange(characters)
                    if end > characters.location, [10, 13].contains(text.character(at: end - 1)) {
                        end = TextCoordinateMap.composedCharacterRange(at: end - 1, in: text).location
                    }
                    return end
                }
                let hit = layout.characterIndex(for: NSPoint(x: x, y: line.midY), in: container,
                                                fractionOfDistanceBetweenInsertionPoints: nil)
                return TextCoordinateMap.clampToCharacterBoundary(
                    max(characters.location, min(hit, NSMaxRange(characters))), in: text)
            }
            let start = offset(left)
            let end = offset(right)
            let selection = NSRange(location: min(start, end), length: abs(end - start))
            if selections.last != selection { selections.append(selection) }
            if anchor.y >= line.minY && anchor.y < line.maxY { primary = selection }
            stop.pointee = ObjCBool(selections.count >= Self.selectionLimit)
        }
        if let first = selections.first { setEditingSelections(selections, primary: primary ?? first) }
    }

    func expandSelection() {
        guard acceptsEditorCommands else { return }
        exitMultiEdit()
        let current = selectedUTF16Range
        let text = textView.string as NSString
        let ast = documentPresentation.map { $0.syntax.selectionAncestors(for: $0.document, containing: current) } ?? []
        let candidates = Self.selectionCandidates(around: current, in: text) + ast
        guard let next = candidates.filter({
            $0.length > current.length && $0.location <= current.location && NSMaxRange($0) >= NSMaxRange(current)
        }).min(by: { $0.length < $1.length }) else { return }
        let history = selectionHistory + [current]
        selectUTF16Range(next)
        selectionHistory = history
        expandedSelection = next
    }

    func shrinkSelection() {
        guard acceptsEditorCommands, selectedUTF16Range == expandedSelection,
              let previous = selectionHistory.last else { return }
        let history = Array(selectionHistory.dropLast())
        selectUTF16Range(previous)
        selectionHistory = history
        expandedSelection = history.isEmpty ? nil : previous
    }

    static func selectionCandidates(around selection: NSRange, in text: NSString) -> [NSRange] {
        var candidates: [NSRange] = []
        if let word = identifier(at: selection.location, in: text) { candidates.append(word) }
        let line = text.lineRange(for: selection)
        var contentEnd = NSMaxRange(line)
        if line.length > 0 {
            text.getLineStart(nil, end: nil, contentsEnd: &contentEnd,
                              for: NSRange(location: NSMaxRange(line) - 1, length: 0))
        }
        candidates.append(NSRange(location: line.location, length: contentEnd - line.location))
        candidates.append(line)
        let windowStart = max(0, selection.location - 4_096)
        let windowEnd = min(text.length, NSMaxRange(selection) + 4_096)
        let window = NSRange(location: windowStart, length: min(12_288, windowEnd - windowStart))
        var stack: [(offset: Int, closing: UInt16)] = []
        var quote: (offset: Int, character: UInt16)?
        func addPair(_ opening: Int, _ closing: Int) {
            candidates.append(NSRange(location: opening + 1, length: closing - opening - 1))
            candidates.append(NSRange(location: opening, length: closing - opening + 1))
        }
        var index = window.location
        while index < NSMaxRange(window) {
            let unit = text.character(at: index)
            if let active = quote {
                if unit == 92 { index += 1 }
                if unit == active.character {
                    addPair(active.offset, index)
                    quote = nil
                }
            } else {
                switch unit {
                case 34, 39, 96: quote = (index, unit)
                case 40: stack.append((index, 41))
                case 91: stack.append((index, 93))
                case 123: stack.append((index, 125))
                case 41, 93, 125:
                    if let active = stack.last, active.closing == unit {
                        stack.removeLast()
                        addPair(active.offset, index)
                    }
                default: break
                }
            }
            index += 1
        }
        return candidates
    }

    static func identifier(at offset: Int, in text: NSString) -> NSRange? {
        var start = min(text.length, offset)
        if !isIdentifier(at: start, in: text), isIdentifier(at: start - 1, in: text) { start -= 1 }
        guard isIdentifier(at: start, in: text) else { return nil }
        start = TextCoordinateMap.composedCharacterRange(at: start, in: text).location
        var end = start
        while start > 0, end - start <= 128, isIdentifier(at: start - 1, in: text) {
            start = TextCoordinateMap.composedCharacterRange(at: start - 1, in: text).location
        }
        while end < text.length, end - start <= 128, isIdentifier(at: end, in: text) {
            end = NSMaxRange(TextCoordinateMap.composedCharacterRange(at: end, in: text))
        }
        guard (1...128).contains(end - start) else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private static func isIdentifier(at offset: Int, in text: NSString) -> Bool {
        guard offset >= 0 && offset < text.length else { return false }
        switch text.character(at: offset) {
        case 48...57, 65...90, 97...122, 95, 36: return true
        case 0...127: return false
        default:
            let range = TextCoordinateMap.composedCharacterRange(at: offset, in: text)
            return text.substring(with: range).unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
            }
        }
    }

    static func enumerateOccurrences(of word: String, in text: NSString, range: NSRange, wholeWord: Bool,
                                     _ visit: (NSRange) -> Bool) {
        let end = NSMaxRange(range)
        var offset = range.location
        while offset < end {
            let match = text.range(of: word, options: .literal, range: NSRange(location: offset, length: end - offset))
            guard match.location != NSNotFound else { return }
            let matchEnd = NSMaxRange(match)
            if !wholeWord || (!isIdentifier(at: match.location - 1, in: text) && !isIdentifier(at: matchEnd, in: text)) {
                if !visit(match) { return }
            }
            offset = matchEnd
        }
    }

    func scheduleOccurrenceHighlight() {
        occurrenceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.highlightWordOccurrences() }
        occurrenceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(110), execute: work)
    }

    func highlightWordOccurrences() {
        guard let presentation = documentPresentation, !presentation.hasPendingText,
              (textView as? EditorTextView)?.isComposing != true, let viewport = visibleCharacters() else {
            clearOccurrenceHighlight()
            return
        }
        let range = selectedUTF16Range
        let text = presentation.storage.string as NSString
        guard let wordRange = Self.identifier(at: range.location, in: text),
              range.length == 0 || range == wordRange else {
            clearOccurrenceHighlight()
            return
        }
        let word = text.substring(with: wordRange)
        var matches: [NSRange] = []
        for part in paneFolds.visibleParts(of: viewport) {
            let bounded = NSRange(location: part.location, length: min(part.length, 12_000))
            Self.enumerateOccurrences(of: word, in: text, range: bounded, wholeWord: true) {
                if $0 != range { matches.append($0) }
                return matches.count < 256
            }
            if matches.count >= 256 { break }
        }
        guard matches != occurrenceHighlights else { return }
        clearOccurrenceHighlight()
        let color = (themePalette?.cursor ?? Theme.cursor).withAlphaComponent(0.09)
        for match in matches { textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: match) }
        occurrenceHighlights = matches
    }

    func clearOccurrenceHighlight() {
        let length = textView.textStorage?.length ?? 0
        for range in occurrenceHighlights where NSMaxRange(range) <= length {
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        }
        occurrenceHighlights.removeAll(keepingCapacity: true)
    }
}
