import Foundation
import LiteEditCore

struct LineLexer {
    let units: [UInt16]
    let language: DocumentLanguage
    let embeddingDepth: Int
    var state: LexerLineState
    var index = 0
    var end = 0
    var hasTerminator = false

    init(units: [UInt16], language: DocumentLanguage, state: LexerLineState, embeddingDepth: Int = 0) {
        self.units = units
        self.language = language
        self.state = state
        self.embeddingDepth = embeddingDepth
    }

    mutating func scanLine(at start: Int, relativeTo origin: Int, tokens: inout [SyntaxTokenSpan]) -> Int {
        index = start
        end = start
        while end < units.count, !Self.isLineEnding(units[end]) { end += 1 }
        hasTerminator = end < units.count
        var next = end
        if hasTerminator {
            next += 1
            if units[end] == 13, next < units.count, units[next] == 10 { next += 1 }
        }
        if start == 0, unit() == 0xFEFF { index += 1 }
        var output = TokenOutput(origin: origin, lineStart: start, tokens: tokens)
        tokens = []
        scanLanguage(output: &output)
        tokens = output.tokens
        return next
    }

    mutating func scanLanguage(output: inout TokenOutput) {
        let joinsPrevious = state.lineContinuation
        state.lineContinuation = false
        switch language {
        case .c, .cpp, .objectiveC, .json, .jsonc: scanCLike(joinsPrevious: joinsPrevious, output: &output)
        case .shell: scanShell(joinsPrevious: joinsPrevious, output: &output)
        case .markdown: scanMarkdown(output: &output)
        case .html, .xml: scanMarkup(output: &output)
        case .makefile, .just, .dockerfile: scanBuildFile(joinsPrevious: joinsPrevious, output: &output)
        case .diff: scanDiff(output: &output)
        case .plainText: break
        default: scanCode(output: &output)
        }
    }

    static func isLineEnding(_ unit: UInt16) -> Bool {
        switch unit {
        case 10, 13, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    func unit(_ offset: Int = 0) -> UInt16 {
        index + offset < end ? units[index + offset] : 0
    }

    static func isDigit(_ value: UInt16) -> Bool { (48...57).contains(value) }
    static func isHexDigit(_ value: UInt16) -> Bool {
        isDigit(value) || (65...70).contains(value) || (97...102).contains(value)
    }
    static func isLetter(_ value: UInt16) -> Bool {
        (65...90).contains(value) || (97...122).contains(value)
    }
    static func isWordStart(_ value: UInt16) -> Bool { isLetter(value) || value == 95 || value >= 128 }
    static func isWord(_ value: UInt16) -> Bool { isWordStart(value) || isDigit(value) }

    mutating func skipSpace() {
        while unit() == 32 || unit() == 9 { index += 1 }
    }

    var isCFamily: Bool { language == .c || language == .cpp || language == .objectiveC }

    mutating func scanCLike(joinsPrevious: Bool, output: inout TokenOutput) {
        let isC = isCFamily
        var canStartDirective = isC && !joinsPrevious
        if index == end, state.modes.last == .lineComment { state.modes.removeLast() }
        if state.escapedCQuote, index < end {
            let start = index
            consumeScalar()
            output.add(start, index, .escape)
        }
        state.escapedCQuote = false
        while index < end {
            let start = index
            let first = unit()
            if state.block != nil {
                scanDelimited(from: start, output: &output)
                continue
            } else if state.modes.last == .blockComment {
                blockComment(from: start, output: &output)
                continue
            } else if state.modes.last == .lineComment ||
                        (language != .json && first == 47 && unit(1) == 47 && state.modes.isEmpty) {
                output.add(start, end, .comment)
                let continues = isC && hasTerminator && units[end - 1] == 92
                state.modes = continues ? [.lineComment] : []
                state.lineContinuation = continues
                index = end
            } else if case let .quote(mark) = state.modes.last {
                cQuote(mark, output: &output)
            } else {
                if state.expectsCHeader, first != 32, first != 9, !(first == 47 && unit(1) == 42),
                   !(first == 92 && index + 1 == end) {
                    state.expectsCHeader = false
                    if first == 60 {
                        index += 1
                        while index < end, unit() != 62 { index += 1 }
                        if unit() == 62 { index += 1 }
                        output.add(start, index, .string)
                        continue
                    }
                }
                switch first {
                case 9, 11, 12, 32:
                    index += 1
                    continue
                case 47 where unit(1) == 42 && language != .json:
                    index += 2
                    state.modes.append(.blockComment)
                    blockComment(from: start, output: &output)
                    continue
                case 35 where canStartDirective:
                    directive(output: &output)
                case 82, 76, 85, 117:
                    if language != .cpp || !scanCppRawString(output: &output) {
                        word(language, output: &output)
                    }
                case 34, 39:
                    index += 1
                    if first == 34 || isC {
                        output.add(start, index, .string)
                        state.modes.append(.quote(first))
                    }
                case 64 where language == .objectiveC:
                    index += 1
                    if unit() == 34 {
                        index += 1
                        output.add(start, index, .string)
                        state.modes.append(.quote(34))
                    } else if Self.isWordStart(unit()) {
                        word(language, output: &output, whenUnknown: .keyword, prefixStart: start)
                    } else {
                        output.add(start, index, .operatorToken)
                    }
                case 48...57:
                    number()
                    output.add(start, index, .number)
                case 45 where !isC && Self.isDigit(unit(1)),
                     46 where isC && Self.isDigit(unit(1)):
                    number()
                    output.add(start, index, .number)
                case 92 where isC && index + 1 == end:
                    state.lineContinuation = hasTerminator
                    index += 1
                    output.add(start, index, .escape)
                case 91, 93, 123, 125, 58, 44:
                    index += 1
                    if !isC || language == .objectiveC { output.add(start, index, .punctuation) }
                    if language == .objectiveC {
                        if first == 91 { state.objectiveCBracketDepth += 1 }
                        if first == 93 { state.objectiveCBracketDepth = max(0, state.objectiveCBracketDepth - 1) }
                    }
                default:
                    if Self.isWordStart(first) {
                        if language == .objectiveC, state.objectiveCBracketDepth > 0 {
                            scanObjectiveCSelector(output: &output)
                        } else {
                            word(language, output: &output)
                        }
                    }
                    else { index += 1 }
                }
            }
            canStartDirective = false
        }
        if isC, hasTerminator, end > output.lineStart, units[end - 1] == 92 {
            state.lineContinuation = true
            if case .quote = state.modes.last {
                var start = end - 1
                while start > output.lineStart, units[start - 1] == 92 { start -= 1 }
                state.escapedCQuote = (end - start).isMultiple(of: 2)
            }
        }
        if !state.lineContinuation {
            if case .quote = state.modes.last { state.modes.removeLast() }
            state.expectsCHeader = false
        }
    }

    private mutating func scanCppRawString(output: inout TokenOutput) -> Bool {
        var prefix = 0
        switch unit() {
        case 76, 85: prefix = 1
        case 117: prefix = unit(1) == 56 ? 2 : 1
        default: break
        }
        guard unit(prefix) == 82, unit(prefix + 1) == 34 else { return false }
        let delimiter = index + prefix + 2
        var finish = delimiter
        while finish < end, finish - delimiter <= 16 {
            let mark = units[finish]
            if mark == 40 {
                startDelimited(after: finish + 1, terminator: [41] + units[delimiter..<finish] + [34],
                               role: .string, output: &output)
                return true
            }
            guard mark > 32, mark < 127, mark != 41, mark != 92 else { break }
            finish += 1
        }
        return false
    }

    private mutating func scanObjectiveCSelector(output: inout TokenOutput) {
        let start = index
        repeat { index += 1 } while Self.isWord(unit())
        let next = relativeUnit(at: afterSpace(at: index))
        let separated = start == output.lineStart || Self.isHorizontalSpace(units[start - 1])
        let selector = next == 58 || next == 93 && separated
        if let role = LexerWordTable.role(of: units, from: start, to: index, language: language) ?? (selector ? .function : nil) {
            output.add(start, index, role)
        }
    }

    mutating func blockComment(from start: Int, output: inout TokenOutput) {
        while index < end {
            if unit() == 42, unit(1) == 47 {
                index += 2
                state.modes.removeLast()
                break
            }
            index += 1
        }
        output.add(start, index, .comment)
    }

    mutating func directive(output: inout TokenOutput) {
        let start = index
        index += 1
        skipSpace()
        let name = index
        while Self.isWord(unit()) { index += 1 }
        output.add(start, index, .attribute)
        let operation = String(decoding: units[name..<index], as: UTF16.self)
        state.expectsCHeader = operation == "include" || operation == "include_next" || operation == "import"
    }

    mutating func cQuote(_ mark: UInt16, output: inout TokenOutput) {
        let start = index
        while index < end {
            switch unit() {
            case mark:
                index += 1
                state.modes.removeLast()
                output.add(start, index, .string)
                return
            case 92:
                output.add(start, index, .string)
                let escape = index
                index += 1
                if index < end {
                    let designator = unit()
                    consumeScalar()
                    if designator == 117 || designator == 85 {
                        let limit = min(end, index + (designator == 117 ? 4 : 8))
                        while index < limit, Self.isHexDigit(unit()) { index += 1 }
                    } else if isCFamily, designator == 120 {
                        while Self.isHexDigit(unit()) { index += 1 }
                    } else if isCFamily, (48...55).contains(designator) {
                        let limit = min(end, index + 2)
                        while index < limit, (48...55).contains(unit()) { index += 1 }
                    }
                } else {
                    state.lineContinuation = isCFamily && hasTerminator
                }
                output.add(escape, index, .escape)
                return
            default:
                index += 1
            }
        }
        output.add(start, index, .string)
    }

    mutating func number() {
        if unit() == 45 { index += 1 }
        let hexadecimal = isCFamily && unit() == 48 && (unit(1) == 120 || unit(1) == 88)
        let binary = isCFamily && unit() == 48 && (unit(1) == 98 || unit(1) == 66)
        if hexadecimal || binary { index += 2 }
        digits(hexadecimal: hexadecimal, binary: binary)
        if !binary, unit() == 46 {
            index += 1
            digits(hexadecimal: hexadecimal, binary: false)
        }
        let exponent = unit() | 32
        if hexadecimal ? exponent == 112 : !binary && exponent == 101 {
            var lookahead = 1
            if unit(lookahead) == 43 || unit(lookahead) == 45 { lookahead += 1 }
            if Self.isDigit(unit(lookahead)) {
                index += lookahead
                digits(hexadecimal: false, binary: false)
            }
        }
        if isCFamily {
            while [70, 76, 85, 102, 108, 117].contains(unit()) { index += 1 }
        }
    }

    mutating func digits(hexadecimal: Bool, binary: Bool) {
        func valid(_ value: UInt16) -> Bool {
            if hexadecimal { return Self.isHexDigit(value) }
            if binary { return value == 48 || value == 49 }
            return Self.isDigit(value)
        }
        while valid(unit()) || (isCFamily && unit() == 39 && valid(unit(1))) { index += 1 }
    }

    mutating func word(_ language: DocumentLanguage, output: inout TokenOutput,
                       whenUnknown: SyntaxTokenRole? = nil, prefixStart: Int? = nil) {
        let start = index
        repeat { index += 1 } while Self.isWord(unit())
        if let role = LexerWordTable.role(of: units, from: start, to: index, language: language) ?? whenUnknown {
            output.add(prefixStart ?? start, index, role)
        }
    }

    mutating func scanShell(joinsPrevious: Bool, output: inout TokenOutput) {
        if !joinsPrevious { state.shellWordBoundary = true }
        if let baseDepth = state.heredocBaseDepth, let heredoc = state.heredocs.first {
            let start = index
            if heredoc.stripTabs { while unit() == 9 { index += 1 } }
            if !joinsPrevious, units[index..<end].elementsEqual(heredoc.delimiter) {
                output.add(index, end, .attribute)
                state.heredocs.removeFirst()
                if baseDepth < state.modes.count { state.modes.removeSubrange(baseDepth...) }
                if state.heredocs.isEmpty { state.heredocBaseDepth = nil }
                return
            }
            index = start
            if !heredoc.expands {
                output.add(start, end, .string)
                return
            }
        }

        while index < end {
            if state.heredocBaseDepth == state.modes.count {
                shellString(mark: nil, output: &output)
            } else if case let .quote(mark) = state.modes.last {
                shellString(mark: mark, output: &output)
            } else {
                shellCode(output: &output)
            }
        }
        if !state.lineContinuation, state.heredocBaseDepth == nil, !state.heredocs.isEmpty {
            if case .quote = state.modes.last { return }
            state.heredocBaseDepth = state.modes.count
        }
    }

    mutating func shellCode(output: inout TokenOutput) {
        let start = index
        let wasBoundary = state.shellWordBoundary
        state.shellWordBoundary = false
        switch unit() {
        case 9, 32, 59, 124, 38, 62:
            index += 1
            state.shellWordBoundary = true
        case 35 where wasBoundary:
            output.add(start, end, .comment)
            index = end
        case 34, 39:
            state.modes.append(.quote(unit()))
            index += 1
            output.add(start, index, .string)
        case 92:
            shellEscape(output: &output)
            if state.lineContinuation { state.shellWordBoundary = wasBoundary }
        case 36:
            if !expansion(output: &output) { index += 1 }
        case 40, 41:
            var closedExpansion = false
            if case let .command(depth, arithmetic) = state.modes.last {
                let depth = depth + (unit() == 40 ? 1 : -1)
                if depth == 0 {
                    state.modes.removeLast()
                    output.add(start, start + 1, .variable)
                    closedExpansion = true
                } else {
                    state.modes[state.modes.count - 1] = .command(depth: depth, arithmetic: arithmetic)
                }
            }
            index += 1
            state.shellWordBoundary = !closedExpansion
        case 60 where unit(1) == 60 && !inShellArithmetic:
            index += 2
            if unit() == 60 {
                index += 1 // here-string
            } else {
                let stripTabs = unit() == 45
                if stripTabs { index += 1 }
                output.add(start, index, .operatorToken)
                readHeredoc(stripTabs: stripTabs, output: &output)
            }
            state.shellWordBoundary = true
        case 60:
            index += 1
            state.shellWordBoundary = true
        case 48...57 where wasBoundary:
            repeat { index += 1 } while Self.isDigit(unit())
            if !Self.isWord(unit()) {
                output.add(start, index, .number)
            } else {
                while Self.isWord(unit()) { index += 1 }
            }
        default:
            if Self.isWordStart(unit()) {
                if wasBoundary { word(.shell, output: &output) }
                else { repeat { index += 1 } while Self.isWord(unit()) }
            } else {
                index += 1
            }
        }
    }

    var inShellArithmetic: Bool {
        if case let .command(_, arithmetic) = state.modes.last { return arithmetic }
        return false
    }

    mutating func shellString(mark: UInt16?, output: inout TokenOutput) {
        let start = index
        while index < end {
            let first = unit()
            if mark == first {
                index += 1
                state.modes.removeLast()
                state.shellWordBoundary = false
                break
            }
            if mark != 39, first == 36 {
                output.add(start, index, .string)
                if expansion(output: &output) { return }
                index += 1
                output.add(index - 1, index, .string)
                return
            }
            if mark != 39, first == 92, shellStringEscapes(unit(1), mark: mark) {
                output.add(start, index, .string)
                shellEscape(output: &output)
                return
            }
            index += 1
        }
        output.add(start, index, .string)
    }

    func shellStringEscapes(_ next: UInt16, mark: UInt16?) -> Bool {
        index + 1 == end || next == 36 || next == 92 || next == 96 || (mark == 34 && next == 34)
    }

    mutating func shellEscape(output: inout TokenOutput) {
        let start = index
        index += 1
        if index < end {
            consumeScalar()
        } else {
            state.lineContinuation = hasTerminator
        }
        output.add(start, index, .escape)
    }

    mutating func consumeScalar() {
        let first = unit()
        index += 1
        if (0xD800...0xDBFF).contains(first), (0xDC00...0xDFFF).contains(unit()) { index += 1 }
    }

    mutating func expansion(output: inout TokenOutput) -> Bool {
        let start = index
        switch unit(1) {
        case 40:
            let arithmetic = unit(2) == 40
            state.modes.append(.command(depth: arithmetic ? 2 : 1, arithmetic: arithmetic))
            index += arithmetic ? 3 : 2
            state.shellWordBoundary = true
        case 123:
            index += 2
            while index < end, unit() != 125 { index += 1 }
            if unit() == 125 { index += 1 }
        case 35, 36, 42, 45, 48...57, 63, 64, 33:
            index += 2
        default:
            guard Self.isWordStart(unit(1)) else { return false }
            index += 2
            while Self.isWord(unit()) { index += 1 }
        }
        output.add(start, index, .variable)
        return true
    }

    mutating func readHeredoc(stripTabs: Bool, output: inout TokenOutput) {
        skipSpace()
        let start = index
        var mark: UInt16?
        var quoted = false
        var delimiter: [UInt16] = []
        while index < end {
            let first = unit()
            if let active = mark {
                if first == active { mark = nil }
                else if active == 34, first == 92, [34, 36, 92, 96].contains(unit(1)) {
                    index += 1
                    delimiter.append(unit())
                } else { delimiter.append(first) }
            } else {
                switch first {
                case 9, 32, 38, 40, 41, 59, 60, 62, 124:
                    break
                case 34, 39:
                    mark = first
                    quoted = true
                    index += 1
                    continue
                case 92 where index + 1 < end:
                    quoted = true
                    index += 1
                    delimiter.append(unit())
                    index += 1
                    continue
                default:
                    delimiter.append(first)
                    index += 1
                    continue
                }
                break
            }
            index += 1
        }
        guard index > start, mark == nil else { return }
        output.add(start, index, .attribute)
        state.heredocs.append(.init(delimiter: delimiter, stripTabs: stripTabs, expands: !quoted))
    }

    struct TokenOutput {
        let origin: Int
        let lineStart: Int
        var tokens: [SyntaxTokenSpan]

        mutating func add(_ start: Int, _ end: Int, _ role: SyntaxTokenRole) {
            guard start < end else { return }
            let relative = start - origin
            if let last = tokens.last, start > lineStart, last.role == role, NSMaxRange(last.range) == relative {
                tokens[tokens.count - 1] = SyntaxTokenSpan(
                    range: NSRange(location: last.range.location, length: end - origin - last.range.location),
                    role: role
                )
            } else {
                tokens.append(SyntaxTokenSpan(range: NSRange(location: relative, length: end - start), role: role))
            }
        }
    }
}
