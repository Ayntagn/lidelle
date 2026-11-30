import Foundation
import LiteEditCore

private struct CodeLexingRules {
    let lineComment: UInt16
    let cBlockComments: Bool
    let nestedComments: Bool

    init(_ language: DocumentLanguage) {
        switch language {
        case .ruby, .yaml, .toml, .graphql, .nginx, .python, .cmake, .hcl, .ini:
            lineComment = 35
        case .sql, .lua:
            lineComment = 45
        case .css:
            lineComment = 0
        default:
            lineComment = 47
        }
        switch language {
        case .ruby, .lua, .zig, .yaml, .toml, .graphql, .nginx, .python, .cmake, .ini:
            cBlockComments = false
        default:
            cBlockComments = true
        }
        nestedComments = language == .swift || language == .rust || language == .kotlin || language == .sql
    }
}

extension LineLexer {
    func matches(_ pattern: [UInt16], at location: Int? = nil) -> Bool {
        let start = location ?? index
        return pattern.count <= end - start && units[start..<(start + pattern.count)].elementsEqual(pattern)
    }

    func matchesASCII(_ pattern: StaticString, at location: Int? = nil) -> Bool {
        let start = location ?? index
        return pattern.withUTF8Buffer { bytes in
            bytes.count <= end - start && bytes.enumerated().allSatisfy { Self.asciiLower(units[start + $0.offset]) == $0.element }
        }
    }

    static func asciiLower(_ unit: UInt16) -> UInt16 { (65...90).contains(unit) ? unit | 32 : unit }
    static func isHorizontalSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 }

    func afterSpace(at start: Int) -> Int {
        var cursor = start
        while cursor < end, Self.isHorizontalSpace(units[cursor]) { cursor += 1 }
        return cursor
    }

    func text(from start: Int, to finish: Int) -> String {
        String(decoding: units[start..<finish], as: UTF16.self)
    }

    func relativeUnit(at location: Int) -> UInt16 {
        location < end ? units[location] : 0
    }

    mutating func scanCode(output: inout TokenOutput) {
        let rules = CodeLexingRules(language)
        let first = afterSpace(at: index)
        let indentation = first - index
        if let scalarIndent = state.yamlScalarIndent {
            if first == end || indentation > scalarIndent {
                output.add(index, end, .string)
                return
            }
            state.yamlScalarIndent = nil
        }
        if state.block?.indentation != nil {
            scanLineDelimitedBlock(output: &output)
            return
        }
        while index < end {
            if state.block != nil {
                scanDelimited(from: index, output: &output)
                continue
            }
            if state.tag != nil {
                scanTagContents(output: &output)
                continue
            }

            let start = index
            let mark = unit()
            if Self.isHorizontalSpace(mark) {
                skipSpace()
            } else if mark == rules.lineComment && (mark == 35 || mark == unit(1))
                        || language == .hcl && mark == 47 && unit(1) == 47
                        || language == .ini && mark == 59 {
                if language == .lua, let bracket = bracketDelimiter(at: index + 2) {
                    startDelimited(after: bracket.end, terminator: bracket.close, role: .comment, output: &output)
                } else {
                    output.add(index, end, .comment)
                    return
                }
            } else if rules.cBlockComments, mark == 47, unit(1) == 42 {
                startDelimited(after: index + 2, terminator: [42, 47], role: .comment,
                               nestedStart: rules.nestedComments ? [47, 42] : [], output: &output)
            } else if mark == 34 || mark == 39 || mark == 96 {
                scanCodeQuote(output: &output)
            } else if language == .csharp, mark == 64, unit(1) == 34 {
                scanCodeQuote(prefix: 1, output: &output)
            } else if mark == 91, (language == .lua || language == .cmake),
                      let bracket = bracketDelimiter(at: index) {
                startDelimited(after: bracket.end, terminator: bracket.close, role: .string, output: &output)
            } else if (language == .ini || language == .toml), mark == 91, index == first {
                output.add(index, end, .type)
                return
            } else if language == .sql, mark == 36, scanSQLDollarQuote(output: &output) {
                continue
            } else if language == .hcl, mark == 60, unit(1) == 60, scanHCLHeredoc(output: &output) {
                return
            } else if language == .ruby, index == output.lineStart, mark == 61,
                      matchesASCII("=begin"), !Self.isWord(unit(6)) {
                state.block = .init(terminator: Array("=end".utf16), role: .comment, indentation: 0)
                output.add(index, end, .comment)
                return
            } else if language == .zig, mark == 92, unit(1) == 92, index == first {
                output.add(index, end, .string)
                return
            } else if language == .yaml, (mark == 124 || mark == 62), yamlBlockIndicator(at: index) {
                output.add(index, index + 1, .operatorToken)
                state.yamlScalarIndent = indentation
                index += 1
            } else if (language == .javascript || language == .typescript), mark == 60,
                      isJSXTag(at: index, first: first) {
                scanTag(output: &output, allowRawHTML: false)
            } else if (language == .css || language == .scss), mark == 35, Self.isHexDigit(unit(1)) {
                scanHexColor(output: &output)
            } else if Self.isDigit(mark) || ((mark == 45 || mark == 46) && Self.isDigit(unit(1))) {
                scanNumber(output: &output)
            } else if Self.isWordStart(mark) || ([36, 64].contains(mark) && Self.isWordStart(unit(1))) {
                scanCodeWord(output: &output)
            } else {
                index += 1
                switch mark {
                case 40, 41, 44, 58, 59, 91, 93, 123, 125:
                    output.add(start, index, .punctuation)
                case 33, 37, 38, 42, 43, 45, 47, 60, 61, 62, 63, 94, 124, 126:
                    output.add(start, index, .operatorToken)
                default: break
                }
            }
        }
    }

    mutating func startDelimited(
        after: Int, terminator: [UInt16], role: SyntaxTokenRole, nestedStart: [UInt16] = [],
        escapes: Bool = false, multiline: Bool = true, interpolation: Bool = false, output: inout TokenOutput
    ) {
        let start = index
        index = after
        state.block = .init(terminator: terminator, role: role, nestedStart: nestedStart, escapes: escapes,
                            interpolation: interpolation)
        scanDelimited(from: start, output: &output)
        if !multiline { state.block = nil }
    }

    mutating func scanDelimited(from start: Int, output: inout TokenOutput) {
        guard var block = state.block else { return }
        var piece = start
        while index < end {
            if unit() == block.terminator[0], matches(block.terminator) {
                index += block.terminator.count
                block.depth -= 1
                if block.depth == 0 {
                    // C# verbatim and SQL single-quoted strings escape doubled delimiters.
                    if !block.escapes, block.role == .string, block.terminator.count == 1,
                       language == .sql || language == .csharp, matches(block.terminator) {
                        index += 1
                        block.depth = 1
                        continue
                    }
                    output.add(piece, index, block.role)
                    state.block = nil
                    return
                }
            } else if let first = block.nestedStart.first, unit() == first, matches(block.nestedStart) {
                index += block.nestedStart.count
                block.depth += 1
            } else if block.escapes, unit() == 92 {
                output.add(piece, index, block.role)
                let escape = index
                index += 1
                if index < end { consumeScalar() }
                output.add(escape, index, .escape)
                piece = index
            } else if block.interpolation, unit() == 36, unit(1) == 123 {
                let expression = index
                index += 2
                var depth = 1
                while index < end, depth > 0, !matches(block.terminator) {
                    if unit() == 123 { depth += 1 }
                    if unit() == 125 { depth -= 1 }
                    index += 1
                }
                output.add(piece, expression, block.role)
                output.add(expression, index, .variable)
                piece = index
            } else {
                index += 1
            }
        }
        output.add(piece, index, block.role)
        state.block = block
    }

    private mutating func scanLineDelimitedBlock(output: inout TokenOutput) {
        guard let block = state.block else { return }
        let first = block.indentation == 0 ? index : afterSpace(at: index)
        if matches(block.terminator, at: first),
           afterSpace(at: first + block.terminator.count) == end {
            output.add(first, first + block.terminator.count, block.role == .comment ? .comment : .attribute)
            state.block = nil
        } else {
            output.add(index, end, block.role)
        }
        index = end
    }

    private mutating func scanCodeQuote(prefix: Int = 0, output: inout TokenOutput) {
        let quote = unit(prefix)
        let triple: Bool
        switch language {
        case .python, .toml: triple = true
        case .kotlin, .swift, .java, .graphql, .csharp: triple = quote == 34
        default: triple = false
        }
        var count = 1
        if triple, unit(prefix + 1) == quote, unit(prefix + 2) == quote {
            count = 3
            if language == .csharp {
                while unit(prefix + count) == quote { count += 1 }
            }
        }
        let multiline = count > 1 || prefix > 0 || language == .sql || language == .yaml ||
            (quote == 96 && (language == .javascript || language == .typescript || language == .go))
        let raw = prefix > 0 || quote == 96 && language == .go ||
            count > 1 && (language == .kotlin || language == .csharp || quote == 39 && language == .toml)
        startDelimited(after: index + prefix + count, terminator: Array(repeating: quote, count: count),
                       role: .string, escapes: !raw && language != .sql, multiline: multiline,
                       interpolation: (quote == 96 && (language == .javascript || language == .typescript)) ||
                           language == .hcl || language == .nginx, output: &output)
    }

    private mutating func scanCodeWord(output: inout TokenOutput) {
        let start = index
        let prefix = unit()
        let prefixed = prefix == 36 || prefix == 64
        if prefixed { index += 1 }
        repeat { index += 1 } while Self.isWord(unit()) ||
            ((language == .css || language == .scss || language == .hcl || language == .yaml) && unit() == 45)

        if prefixed {
            output.add(start, index, prefix == 36 ? .variable : .attribute)
        } else if let role = LexerWordTable.role(of: units, from: start, to: index, language: language) {
            output.add(start, index, role)
        } else {
            let following = relativeUnit(at: afterSpace(at: index))
            switch language {
            case .css, .scss, .yaml:
                if following == 58 { output.add(start, index, .property) }
            case .hcl, .cmake, .toml, .ini:
                if following == 61 { output.add(start, index, .property) }
                else if following == 40 { output.add(start, index, .function) }
            default:
                if following == 40 { output.add(start, index, .function) }
            }
        }
    }

    private mutating func scanNumber(output: inout TokenOutput) {
        let start = index
        if unit() == 45 { index += 1 }
        let marker = Self.asciiLower(unit(1))
        if unit() == 48, marker == 120 || marker == 98 || marker == 111 {
            index += 2
            while Self.isHexDigit(unit()) || unit() == 95 { index += 1 }
        } else {
            while Self.isDigit(unit()) || unit() == 95 { index += 1 }
            if unit() == 46, unit(1) != 46 {
                index += 1
                while Self.isDigit(unit()) || unit() == 95 { index += 1 }
            }
            if Self.asciiLower(unit()) == 101 {
                let signOffset = (unit(1) == 43 || unit(1) == 45) ? 2 : 1
                if Self.isDigit(unit(signOffset)) {
                    index += signOffset + 1
                    while Self.isDigit(unit()) || unit() == 95 { index += 1 }
                }
            }
        }
        if language == .css || language == .scss {
            while Self.isLetter(unit()) || unit() == 37 { index += 1 }
        }
        output.add(start, index, .number)
    }

    private mutating func scanHexColor(output: inout TokenOutput) {
        let start = index
        index += 1
        while Self.isHexDigit(unit()) { index += 1 }
        let count = index - start - 1
        output.add(start, index, [3, 4, 6, 8].contains(count) && !Self.isWord(unit()) ? .number : .attribute)
    }

    private func bracketDelimiter(at start: Int) -> (end: Int, close: [UInt16])? {
        guard relativeUnit(at: start) == 91 else { return nil }
        var mark = start + 1
        while relativeUnit(at: mark) == 61 { mark += 1 }
        guard relativeUnit(at: mark) == 91, mark - start <= 32 else { return nil }
        return (mark + 1, [93] + Array(repeating: 61, count: mark - start - 1) + [93])
    }

    private mutating func scanSQLDollarQuote(output: inout TokenOutput) -> Bool {
        var mark = index + 1
        if Self.isWordStart(relativeUnit(at: mark)) {
            repeat { mark += 1 } while Self.isWord(relativeUnit(at: mark))
        }
        guard relativeUnit(at: mark) == 36, mark - index <= 64 else { return false }
        startDelimited(after: mark + 1, terminator: Array(units[index...mark]), role: .string, output: &output)
        return true
    }

    private mutating func scanHCLHeredoc(output: inout TokenOutput) -> Bool {
        let stripIndent = unit(2) == 45
        let first = index + (stripIndent ? 3 : 2)
        var last = first
        while Self.isWord(relativeUnit(at: last)) { last += 1 }
        guard last > first, afterSpace(at: last) == end, last - first <= 64 else { return false }
        state.block = .init(terminator: Array(units[first..<last]), role: .string,
                            indentation: stripIndent ? 1 : 0)
        output.add(index, last, .attribute)
        return true
    }

    private func yamlBlockIndicator(at start: Int) -> Bool {
        var cursor = start + 1
        while cursor < end, units[cursor] == 43 || units[cursor] == 45 || Self.isDigit(units[cursor]) {
            cursor += 1
        }
        cursor = afterSpace(at: cursor)
        return cursor == end || units[cursor] == 35
    }

    private func isJSXTag(at start: Int, first: Int) -> Bool {
        if unit(1) == 47 { return Self.isLetter(unit(2)) || unit(2) == 62 }
        guard Self.isLetter(unit(1)) || unit(1) == 62 else { return false }
        if start == first { return true }
        var previous = start - 1
        while previous > first, Self.isHorizontalSpace(units[previous]) { previous -= 1 }
        return [40, 44, 58, 61, 62, 63, 91, 123].contains(units[previous]) || units[previous] == 110
    }
}
