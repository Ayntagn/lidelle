import Foundation

public struct GitDiffCell: Sendable {
    public let lineNumber: Int?
    public let lineIndex: Int?
    public let text: String
    public let kind: GitDiffLineKind
    public let changedSpans: [NSRange]

    fileprivate init(_ line: GitDiffLine, lineNumber: Int?, lineIndex: Int? = nil, changedSpans: [NSRange] = []) {
        self.lineNumber = lineNumber
        self.lineIndex = lineIndex
        text = line.text
        kind = line.kind
        self.changedSpans = changedSpans
    }
}

public struct GitDiffRow: Sendable {
    public let left: GitDiffCell?
    public let right: GitDiffCell?
}

public extension GitDiffHunk {
    var sideBySideRows: [GitDiffRow] {
        var rows: [GitDiffRow] = []
        var deleted: [(index: Int, line: GitDiffLine)] = []
        var added: [(index: Int, line: GitDiffLine)] = []
        var oldEnd: GitDiffLine?
        var newEnd: GitDiffLine?
        var previous: GitDiffLineKind?

        func appendChanges() {
            for i in 0..<max(deleted.count, added.count) {
                let left = deleted.indices.contains(i) ? deleted[i] : nil
                let right = added.indices.contains(i) ? added[i] : nil
                let spans = left.flatMap { left in right.map { WordChanges.spans(old: left.line.text, new: $0.line.text) } }
                let leftCell = left.map { GitDiffCell($0.line, lineNumber: $0.line.oldLineNumber,
                                                     lineIndex: $0.index, changedSpans: spans?.old ?? []) }
                let rightCell = right.map { GitDiffCell($0.line, lineNumber: $0.line.newLineNumber,
                                                        lineIndex: $0.index, changedSpans: spans?.new ?? []) }
                rows.append(GitDiffRow(left: leftCell, right: rightCell))
            }
            if oldEnd != nil || newEnd != nil {
                rows.append(GitDiffRow(left: oldEnd.map { GitDiffCell($0, lineNumber: nil) },
                                       right: newEnd.map { GitDiffCell($0, lineNumber: nil) }))
            }
            deleted.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
            oldEnd = nil
            newEnd = nil
        }

        for (index, line) in lines.enumerated() {
            switch line.kind {
            case .context:
                appendChanges()
                rows.append(GitDiffRow(left: GitDiffCell(line, lineNumber: line.oldLineNumber),
                                       right: GitDiffCell(line, lineNumber: line.newLineNumber)))
            case .deletion: deleted.append((index, line))
            case .addition: added.append((index, line))
            case .noNewline:
                switch previous {
                case .deletion: oldEnd = line
                case .addition: newEnd = line
                case .context:
                    let cell = GitDiffCell(line, lineNumber: nil)
                    rows.append(GitDiffRow(left: cell, right: cell))
                default: break
                }
            }
            previous = line.kind
        }
        appendChanges()
        return rows
    }
}

private enum WordChanges {
    private enum TokenKind {
        case word, whitespace, individual
    }

    private struct Token {
        let text: Substring
        let range: NSRange
    }

    static func spans(old: String, new: String) -> (old: [NSRange], new: [NSRange]) {
        let oldTokens = tokens(old)
        let newTokens = tokens(new)
        let sharedLimit = min(oldTokens.count, newTokens.count)
        var start = 0
        while start < sharedLimit && oldTokens[start].text == newTokens[start].text { start += 1 }
        var suffix = 0
        while suffix < sharedLimit - start &&
                oldTokens[oldTokens.count - 1 - suffix].text == newTokens[newTokens.count - 1 - suffix].text {
            suffix += 1
        }

        let oldMiddle = oldTokens[start..<(oldTokens.count - suffix)]
        let newMiddle = newTokens[start..<(newTokens.count - suffix)]
        let matches = matchingTokens(oldMiddle, newMiddle)
        return (unmatchedSpans(oldMiddle, matched: matches.old), unmatchedSpans(newMiddle, matched: matches.new))
    }

    private static func matchingTokens(_ old: ArraySlice<Token>, _ new: ArraySlice<Token>) -> (old: Set<Int>, new: Set<Int>) {
        // Restrict the LCS matrix for minified files and very long changed lines.
        // Common prefix and suffix tokens are already accounted for on either path.
        guard !old.isEmpty, !new.isEmpty, old.count <= 16_384 / new.count else { return ([], []) }
        let columns = new.count + 1
        var lcs = [Int](repeating: 0, count: (old.count + 1) * columns)
        for row in (0..<old.count).reversed() {
            for column in (0..<new.count).reversed() {
                let offset = row * columns + column
                if old[old.startIndex + row].text == new[new.startIndex + column].text {
                    lcs[offset] = 1 + lcs[offset + columns + 1]
                } else {
                    lcs[offset] = max(lcs[offset + columns], lcs[offset + 1])
                }
            }
        }
        var row = 0
        var column = 0
        var oldMatches: Set<Int> = []
        var newMatches: Set<Int> = []
        while row < old.count && column < new.count {
            let oldIndex = old.startIndex + row
            let newIndex = new.startIndex + column
            if old[oldIndex].text == new[newIndex].text {
                oldMatches.insert(oldIndex)
                newMatches.insert(newIndex)
                row += 1
                column += 1
            } else if lcs[(row + 1) * columns + column] >= lcs[row * columns + column + 1] {
                row += 1
            } else {
                column += 1
            }
        }
        return (oldMatches, newMatches)
    }

    private static func unmatchedSpans(_ tokens: ArraySlice<Token>, matched: Set<Int>) -> [NSRange] {
        var spans: [NSRange] = []
        for index in tokens.indices where !matched.contains(index) {
            let range = tokens[index].range
            if let last = spans.last, NSMaxRange(last) == range.location {
                spans[spans.count - 1].length += range.length
            } else {
                spans.append(range)
            }
        }
        return spans
    }

    private static func tokens(_ line: String) -> [Token] {
        var result: [Token] = []
        var offset = 0
        var tokenOffset = 0
        var tokenStart = line.startIndex
        var previous: TokenKind?
        for index in line.indices {
            let character = line[index]
            let kind = tokenKind(character)
            if let previous, previous != kind || kind == .individual {
                result.append(Token(text: line[tokenStart..<index], range: NSRange(location: tokenOffset, length: offset - tokenOffset)))
                tokenStart = index
                tokenOffset = offset
            }
            previous = kind
            offset += character.utf16.count
        }
        if offset > tokenOffset {
            result.append(Token(text: line[tokenStart...], range: NSRange(location: tokenOffset, length: offset - tokenOffset)))
        }
        return result
    }

    private static func tokenKind(_ character: Character) -> TokenKind {
        if character.isWhitespace { return .whitespace }
        guard let scalar = character.unicodeScalars.first else { return .individual }
        // Keep CJK characters distinct where the script does not require word separators.
        switch scalar.value {
        case 0x1100...0x11FF, 0x3040...0x30FF, 0x3130...0x318F, 0x31F0...0x31FF, 0x3400...0x9FFF,
             0xA960...0xA97F, 0xAC00...0xD7FF, 0xF900...0xFAFF, 0xFF66...0xFFDC,
             0x1AFF0...0x1B16F, 0x20000...0x2FA1F, 0x30000...0x323AF:
            return .individual
        default:
            return character.isLetter || character.isNumber || character == "_" ? .word : .individual
        }
    }
}
