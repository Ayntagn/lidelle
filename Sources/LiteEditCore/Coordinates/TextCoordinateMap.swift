import Foundation

package struct TextPosition: Equatable, Sendable {
    package let line: Int
    package let utf16Column: Int

    package init(line: Int, utf16Column: Int) {
        self.line = line
        self.utf16Column = utf16Column
    }
}

package struct TextCoordinateMap {
    private struct Line {
        var start: Int
        var contentEnd: Int
        var hasNonLFEnding = false
    }

    private var text: NSString
    private var lines: [Line]
    private var nonLFEndings: Int
    private let usesLSPLineEndings: Bool

    package init(_ text: String) {
        self.init(text as NSString)
    }

    private init(_ text: NSString) {
        let scanned = Self.scan(text, from: 0, until: nil)
        self.text = text
        self.lines = scanned.lines
        self.nonLFEndings = scanned.nonLFEndings
        self.usesLSPLineEndings = false
    }

    // LSP line breaks are LF, CRLF, and CR. Unicode paragraph separators
    // still occupy columns in the protocol even when TextKit wraps them.
    package init(lspText content: String) {
        text = content as NSString
        usesLSPLineEndings = true
        nonLFEndings = 0
        lines = []
        var start = 0
        var previousWasCR = false
        for (offset, unit) in content.utf16.enumerated() {
            if unit == 0x0A || unit == 0x0D {
                if unit != 0x0A || !previousWasCR {
                    lines.append(Line(start: start, contentEnd: offset))
                }
                start = offset + 1
            }
            previousWasCR = unit == 0x0D
        }
        lines.append(Line(start: start, contentEnd: text.length))
    }

    // NSTextStorage reports a range in the new text and a signed change in length.
    // Include the surrounding lines because an edit can join or split a CRLF pair.
    package mutating func update(_ content: String, editedRange: NSRange, changeInLength delta: Int) {
        if usesLSPLineEndings {
            self = Self(lspText: content)
            return
        }
        let updated = content as NSString
        guard updated.length - text.length == delta, editedRange.location >= 0,
              editedRange.location <= updated.length, editedRange.length >= 0,
              editedRange.length <= updated.length - editedRange.location else {
            self = Self(updated)
            return
        }
        let oldEnd = NSMaxRange(editedRange) - delta
        guard oldEnd >= editedRange.location, oldEnd <= text.length else {
            self = Self(updated)
            return
        }

        let first = max(0, lineIndex(at: editedRange.location) - 1)
        let suffix = min(lines.count, lineIndex(at: oldEnd) + 2)
        let resumeAt = suffix < lines.count ? lines[suffix].start + delta : nil
        let scanned = Self.scan(updated, from: lines[first].start, until: resumeAt)
        if let resumeAt, scanned.end != resumeAt {
            self = Self(updated)
            return
        }

        if delta != 0 {
            for index in suffix..<lines.count {
                lines[index].start += delta
                lines[index].contentEnd += delta
            }
        }
        for line in lines[first..<suffix] where line.hasNonLFEnding { nonLFEndings -= 1 }
        nonLFEndings += scanned.nonLFEndings
        lines.replaceSubrange(first..<suffix, with: scanned.lines)
        text = updated
    }

    private static func scan(
        _ text: NSString, from start: Int, until end: Int?
    ) -> (lines: [Line], end: Int, nonLFEndings: Int) {
        var cursor = start
        var lines: [Line] = []
        var nonLFEndings = 0
        while cursor < (end ?? text.length) {
            var next = 0
            var contentEnd = 0
            text.getLineStart(nil, end: &next, contentsEnd: &contentEnd,
                              for: NSRange(location: cursor, length: 0))
            let hasNonLFEnding = contentEnd < next && text.character(at: next - 1) != 0x0A
            if hasNonLFEnding { nonLFEndings += 1 }
            lines.append(Line(start: cursor, contentEnd: contentEnd, hasNonLFEnding: hasNonLFEnding))
            cursor = next
        }
        if end == nil, lines.last?.contentEnd != text.length {
            lines.append(Line(start: text.length, contentEnd: text.length))
        }
        return (lines, cursor, nonLFEndings)
    }

    package var lineCount: Int { lines.count }

    package func position(atUTF16Offset offset: Int) -> TextPosition {
        let offset = clampToCharacterBoundary(offset)
        let line = lineIndex(at: offset)
        return TextPosition(line: line, utf16Column: offset - lines[line].start)
    }

    /// The UI map also recognizes CR and Unicode line separators. For those
    /// documents the parser's LF-only buffer supplies its own edit points.
    package func lfPosition(atUTF16Offset offset: Int) -> TextPosition? {
        guard nonLFEndings == 0, offset >= 0, offset <= text.length else { return nil }
        let line = lineIndex(at: offset)
        return TextPosition(line: line, utf16Column: offset - lines[line].start)
    }

    private func lineIndex(at offset: Int) -> Int {
        var lower = 0
        var upper = lines.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].start <= offset { lower = middle } else { upper = middle }
        }
        return lower
    }

    package func utf16Offset(for position: TextPosition) -> Int {
        let line = max(0, min(position.line, lines.count - 1))
        let start = lines[line].start
        let column = max(0, min(position.utf16Column, lines[line].contentEnd - start))
        return clampToCharacterBoundary(start + column)
    }

    package func exactPosition(atUTF16Offset offset: Int) -> TextPosition? {
        guard isScalarBoundary(offset) else { return nil }
        let line = lineIndex(at: offset)
        guard offset <= lines[line].contentEnd else { return nil }
        return TextPosition(line: line, utf16Column: offset - lines[line].start)
    }

    package func exactUTF16Offset(for position: TextPosition) -> Int? {
        guard lines.indices.contains(position.line) else { return nil }
        let line = lines[position.line]
        let column = position.utf16Column
        guard (0...(line.contentEnd - line.start)).contains(column) else { return nil }
        let offset = line.start + column
        return isScalarBoundary(offset) ? offset : nil
    }

    private func isScalarBoundary(_ offset: Int) -> Bool {
        guard (0...text.length).contains(offset) else { return false }
        return offset == text.length || !(0xDC00...0xDFFF).contains(text.character(at: offset))
    }

    package func uiLine(atUTF16Offset offset: Int) -> Int {
        lineIndex(at: offset) + 1
    }

    package func uiPosition(atUTF16Offset offset: Int) -> (line: Int, column: Int) {
        let position = position(atUTF16Offset: offset)
        return (position.line + 1, position.utf16Column + 1)
    }

    package func utf16Offset(forOneBasedLine line: Int, column: Int) -> Int {
        utf16Offset(for: TextPosition(line: max(line, 1) - 1, utf16Column: max(column, 1) - 1))
    }

    package func lineRange(forOneBasedLine line: Int) -> NSRange? {
        guard line > 0, line <= lines.count else { return nil }
        let start = lines[line - 1].start
        let end = line < lines.count ? lines[line].start : text.length
        return NSRange(location: start, length: end - start)
    }

    package func clampToCharacterBoundary(_ offset: Int) -> Int {
        Self.clampToCharacterBoundary(offset, in: text)
    }

    package static func clampToCharacterBoundary(_ offset: Int, in text: NSString) -> Int {
        let offset = max(0, min(offset, text.length))
        guard offset > 0, offset < text.length else { return offset }
        return composedCharacterRange(at: offset, in: text).location
    }

    package static func composedCharacterRange(at offset: Int, in text: NSString) -> NSRange {
        if text.character(at: offset) == 0x0D, offset + 1 < text.length, text.character(at: offset + 1) == 0x0A {
            return NSRange(location: offset, length: 2)
        }
        if text.character(at: offset) == 0x0A, offset > 0, text.character(at: offset - 1) == 0x0D {
            return NSRange(location: offset - 1, length: 2)
        }
        return text.rangeOfComposedCharacterSequence(at: offset)
    }
}
