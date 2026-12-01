import Foundation
import LiteEditCore

package func codeBlockSyntaxTokens(_ content: String, language: DocumentLanguage) -> [SyntaxTokenSpan] {
    let range = NSRange(location: 0, length: content.utf16.count)
    if let session = ResumableLexerSession(language: language, content: content, revision: 0) {
        return session.snapshot().tokens(in: range)
    }
    var tokens: [SyntaxTokenSpan] = []
    RegexSyntaxEngine.cached(for: language).enumerateLineTokens(in: content, range: range) { tokens.append($0) }
    return tokens
}

struct LexerLineState: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case blockComment, lineComment, quote(UInt16), command(depth: Int, arithmetic: Bool)
    }

    struct Heredoc: Equatable, Sendable {
        let delimiter: [UInt16]
        let stripTabs: Bool
        let expands: Bool
    }

    var modes: [Mode] = []
    var lineContinuation = false
    var expectsCHeader = false
    var escapedCQuote = false
    var objectiveCBracketDepth = 0
    var shellWordBoundary = true
    var heredocs: [Heredoc] = []
    var heredocBaseDepth: Int?
    var block: LexerDelimitedBlock?
    var embedding: LexerEmbedding?
    var tag: LexerTag?
    var yamlScalarIndent: Int?

    var retainedBytes: Int {
        var bytes = modes.capacity * MemoryLayout<Mode>.stride + heredocs.capacity * MemoryLayout<Heredoc>.stride
        for heredoc in heredocs { bytes += heredoc.delimiter.capacity * MemoryLayout<UInt16>.stride }
        if let block { bytes += (block.terminator.capacity + block.nestedStart.capacity) * MemoryLayout<UInt16>.stride }
        if case let .active(_, _, state) = embedding { bytes += MemoryLayout<Self>.stride + state.retainedBytes }
        if let value = tag?.rawValue { bytes += value.utf8.count }
        return bytes
    }
}

struct LexerDelimitedBlock: Equatable, Sendable {
    let terminator: [UInt16]
    let role: SyntaxTokenRole
    var nestedStart: [UInt16] = []
    var depth = 1
    var escapes = false
    var interpolation = false
    var indentation: Int?
}

enum LexerBoundary: Equatable, Sendable {
    case fence(UInt16, Int)
    case rawHTML(HTMLRawTag)
    case recipe
}

indirect enum LexerEmbedding: Equatable, Sendable {
    case active(LexerBoundary, DocumentLanguage?, LexerLineState)
}

enum HTMLRawTag: Equatable, Sendable {
    case script, style
}

struct LexerTag: Equatable, Sendable {
    let rawTag: HTMLRawTag?
    var language: DocumentLanguage?
    var expectsLanguage = false
    var readingValue = false
    var quote: UInt16?
    var rawValue: String?
}

/// Each block holds the complete incoming state and relative token offsets for
/// up to 64 physical lines. Relative offsets let an unchanged suffix survive
/// an edit that moves it without rewriting each token.
struct LexerSnapshot: Sendable {
    struct Checkpoint: Sendable {
        var offset: Int
        let state: LexerLineState
        let tokens: [SyntaxTokenSpan]
    }

    fileprivate let checkpoints: [Checkpoint]
    fileprivate let length: Int

    func tokens(in range: NSRange) -> [SyntaxTokenSpan] {
        guard range.fits(in: length), range.length > 0, !checkpoints.isEmpty else { return [] }
        let end = NSMaxRange(range)
        var index = checkpointIndex(at: range.location)
        var result: [SyntaxTokenSpan] = []
        while index < checkpoints.count {
            let checkpoint = checkpoints[index]
            guard checkpoint.offset < end else { break }
            let lower = range.location - checkpoint.offset
            let upper = end - checkpoint.offset
            var first = 0
            var last = checkpoint.tokens.count
            while first < last {
                let middle = first + (last - first) / 2
                if NSMaxRange(checkpoint.tokens[middle].range) <= lower { first = middle + 1 }
                else { last = middle }
            }
            for token in checkpoint.tokens[first...] {
                if token.range.location >= upper { break }
                result.append(SyntaxTokenSpan(range: NSRange(location: checkpoint.offset + token.range.location,
                                                             length: token.range.length), role: token.role))
            }
            index += 1
        }
        return result
    }

    fileprivate func checkpointIndex(at offset: Int) -> Int {
        var low = 0
        var high = checkpoints.count
        while low + 1 < high {
            let mid = low + (high - low) / 2
            if checkpoints[mid].offset <= offset { low = mid } else { high = mid }
        }
        return low
    }
}

/// The mutable text belongs to the syntax worker. Published snapshots share
/// only immutable checkpoint/token arrays, so viewport queries need no locks.
final class ResumableLexerSession {
    static let checkpointInterval = 64
    let language: DocumentLanguage
    private(set) var revision: Int
    private var units: [UInt16]
    private var current: LexerSnapshot

    static func supports(_ language: DocumentLanguage) -> Bool {
        switch language {
        case .go, .swift, .rust, .typescript, .python, .plainText: return false
        default: return true
        }
    }

    init?(language: DocumentLanguage, content: String, revision: Int, cancellation: SyntaxCancellation? = nil) {
        guard Self.supports(language), cancellation?.isCancelled != true else { return nil }
        self.language = language
        self.revision = revision
        units = Array(content.utf16)
        current = LexerSnapshot(checkpoints: [], length: units.count)
        guard let result = scan(start: 0, state: LexerLineState(), prefix: [], edit: nil,
                                cancellation: cancellation) else { return nil }
        current = result.snapshot
    }

    func snapshot() -> LexerSnapshot { current }

    var estimatedRetainedBytes: Int {
        let checkpoints = current.checkpoints
        let base = units.capacity * MemoryLayout<UInt16>.stride + checkpoints.capacity * MemoryLayout<LexerSnapshot.Checkpoint>.stride
        return checkpoints.reduce(base) {
            $0 + $1.tokens.capacity * MemoryLayout<SyntaxTokenSpan>.stride + $1.state.retainedBytes
        }
    }

    func applyEdit(_ edit: SyntaxEdit, content: String, revision: Int, baseRevision: Int? = nil,
                   cancellation: SyntaxCancellation? = nil) throws -> NSRange {
        try cancellation?.check()
        let text = content as NSString
        guard (baseRevision ?? revision - 1) == self.revision, revision > self.revision,
              edit.oldRange.location == edit.newRange.location,
              edit.oldRange.fits(in: units.count), edit.newRange.fits(in: text.length),
              text.length - units.count == edit.delta else { throw TreeSitterError.invalidEdit }
        let oldEnd = NSMaxRange(edit.oldRange)
        let newEnd = NSMaxRange(edit.newRange)
        let start = edit.oldRange.location
        guard start == units.count || !Self.isTrailingSurrogate(units[start]),
              oldEnd == units.count || !Self.isTrailingSurrogate(units[oldEnd]),
              start == text.length || !Self.isTrailingSurrogate(text.character(at: start)),
              newEnd == text.length || !Self.isTrailingSurrogate(text.character(at: newEnd)) else {
            throw TreeSitterError.invalidEdit
        }
        let replacement = Array(text.substring(with: edit.newRange).utf16)
        guard replacement.count == edit.newRange.length else { throw TreeSitterError.invalidEdit }

        // At a checkpoint boundary, include the previous physical line. A
        // replacement can turn its final bare CR into the first half of CRLF.
        let index = current.checkpointIndex(at: max(0, start - 1))
        let checkpoint = current.checkpoints.isEmpty ? nil : current.checkpoints[index]
        let oldUnits = cancellation == nil ? [] : Array(units[start..<oldEnd])
        units.replaceSubrange(start..<oldEnd, with: replacement)
        let resume = checkpoint?.offset ?? 0
        guard let result = scan(start: resume, state: checkpoint?.state ?? LexerLineState(),
                                prefix: Array(current.checkpoints.prefix(index)), edit: edit,
                                cancellation: cancellation) else {
            units.replaceSubrange(start..<newEnd, with: oldUnits)
            throw CancellationError()
        }
        current = result.snapshot
        self.revision = revision
        return NSRange(location: resume, length: result.reusedSuffixOffset - resume)
    }

    private static func isTrailingSurrogate(_ unit: UInt16) -> Bool { (0xDC00...0xDFFF).contains(unit) }

    private func scan(
        start: Int, state: LexerLineState, prefix: [LexerSnapshot.Checkpoint], edit: SyntaxEdit?,
        cancellation: SyntaxCancellation?
    ) -> (snapshot: LexerSnapshot, reusedSuffixOffset: Int)? {
        var lexer = LineLexer(units: units, language: language, state: state)
        var checkpoints = prefix
        var offset = start
        var checkpointStart = start
        var checkpointState = state
        var lineCount = 0
        var tokens: [SyntaxTokenSpan] = []
        let oldEnd = edit.map { NSMaxRange($0.oldRange) } ?? 0
        var candidate = current.checkpointIndex(at: oldEnd)
        if candidate < current.checkpoints.count, current.checkpoints[candidate].offset < oldEnd {
            candidate += 1
        }

        func finishBlock() {
            guard lineCount > 0 else { return }
            checkpoints.append(.init(offset: checkpointStart, state: checkpointState, tokens: tokens))
            checkpointStart = offset
            checkpointState = lexer.state
            tokens = []
            lineCount = 0
        }

        while offset < units.count {
            if lineCount == 0, cancellation?.isCancelled == true { return nil }
            if let edit, offset >= NSMaxRange(edit.newRange) {
                let oldOffset = offset - edit.delta
                while candidate < current.checkpoints.count, current.checkpoints[candidate].offset < oldOffset {
                    candidate += 1
                }
                if candidate < current.checkpoints.count {
                    let checkpoint = current.checkpoints[candidate]
                    if checkpoint.offset == oldOffset, checkpoint.state == lexer.state {
                        finishBlock()
                        for var reused in current.checkpoints[candidate...] {
                            reused.offset += edit.delta
                            checkpoints.append(reused)
                        }
                        return (LexerSnapshot(checkpoints: checkpoints, length: units.count), offset)
                    }
                }
            }
            offset = lexer.scanLine(at: offset, relativeTo: checkpointStart, tokens: &tokens)
            lineCount += 1
            if lineCount == Self.checkpointInterval { finishBlock() }
        }
        finishBlock()
        return (LexerSnapshot(checkpoints: checkpoints, length: units.count), units.count)
    }
}
