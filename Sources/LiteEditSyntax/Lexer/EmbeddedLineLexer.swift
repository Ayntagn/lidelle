import Foundation
import LiteEditCore

extension LineLexer {
    private static let maximumEmbeddingDepth = 8

    private func embeddedState(
        language: DocumentLanguage?, previous: LexerLineState, through limit: Int, output: inout TokenOutput
    ) -> LexerLineState {
        guard let language, embeddingDepth < Self.maximumEmbeddingDepth else {
            output.add(index, limit, .string)
            return previous
        }
        var embedded = LineLexer(units: units, language: language, state: previous, embeddingDepth: embeddingDepth + 1)
        embedded.index = index
        embedded.end = limit
        embedded.hasTerminator = hasTerminator && limit == end
        embedded.scanLanguage(output: &output)
        return embedded.state
    }

    mutating func scanMarkdown(output: inout TokenOutput) {
        let first = afterSpace(at: index)
        if case let .active(.fence(mark, count), language, previous) = state.embedding {
            if let fence = markdownFence(at: first), fence.mark == mark, fence.count >= count,
               afterSpace(at: first + fence.count) == end {
                output.add(first, first + fence.count, .keyword)
                state.embedding = nil
            } else {
                let next = embeddedState(language: language, previous: previous, through: end, output: &output)
                state.embedding = .active(.fence(mark, count), language, next)
            }
            return
        }

        if state.block == nil, let fence = markdownFence(at: first) {
            let infoStart = afterSpace(at: first + fence.count)
            var infoEnd = infoStart
            while infoEnd < end, !Self.isHorizontalSpace(units[infoEnd]) { infoEnd += 1 }
            let hint = infoEnd - infoStart <= 64 ? text(from: infoStart, to: infoEnd) : ""
            guard fence.mark != 96 || !units[infoStart..<end].contains(96) else {
                scanMarkdownInline(output: &output)
                return
            }
            let language = LanguageDetector.language(forAlias: hint)
            state.embedding = .active(.fence(fence.mark, fence.count), language, LexerLineState())
            output.add(first, first + fence.count, .keyword)
            output.add(infoStart, infoEnd, .type)
            return
        }

        if state.block == nil, first < end {
            let mark = units[first]
            var run = first
            while run < end, units[run] == mark { run += 1 }
            if mark == 35, first - index <= 3, run - first <= 6,
               run == end || Self.isHorizontalSpace(units[run]) {
                output.add(first, end, .keyword)
                return
            }
            if mark == 62 {
                output.add(first, run, .comment)
                index = run
            } else if [42, 43, 45].contains(mark), Self.isHorizontalSpace(relativeUnit(at: first + 1)) {
                output.add(first, first + 1, .keyword)
                index = first + 1
            } else if (mark == 45 || mark == 61 || mark == 42), run - first >= 3, afterSpace(at: run) == end {
                output.add(first, run, .keyword)
                return
            }
        }
        scanMarkdownInline(output: &output)
    }

    private func markdownFence(at start: Int) -> (mark: UInt16, count: Int)? {
        guard start - index <= 3, start < end, units[index..<start].allSatisfy({ $0 == 32 }),
              units[start] == 96 || units[start] == 126 else { return nil }
        let mark = units[start]
        var cursor = start
        while cursor < end, units[cursor] == mark { cursor += 1 }
        return cursor - start >= 3 ? (mark, cursor - start) : nil
    }

    private mutating func scanMarkdownInline(output: inout TokenOutput) {
        while index < end {
            let start = index
            let mark = unit()
            if state.block != nil {
                scanDelimited(from: start, output: &output)
            } else if mark == 60, matchesASCII("<!--") {
                startDelimited(after: start + 4, terminator: [45, 45, 62], role: .comment, output: &output)
            } else if mark == 96 || mark == 42 || mark == 95 {
                repeat { index += 1 } while unit() == mark
                let count = index - start
                if mark != 96, Self.isHorizontalSpace(unit()) { continue }
                var last = index
                let inlineEnd = min(end, index + 1024)
                while last < inlineEnd {
                    if units[last] == mark {
                        let closing = last
                        repeat { last += 1 } while relativeUnit(at: last) == mark
                        if last - closing == count {
                            output.add(start, last, mark == 96 ? .string : count == 2 ? .function : .type)
                            index = last
                            break
                        }
                    } else {
                        last += 1
                    }
                }
            } else if mark == 91, let linkEnd = markdownLinkEnd() {
                index = linkEnd
                output.add(start, index, .type)
            } else {
                index += 1
            }
        }
    }

    private func markdownLinkEnd() -> Int? {
        var cursor = index + 1
        while cursor < end, units[cursor] != 93, units[cursor] != 91 { cursor += 1 }
        guard relativeUnit(at: cursor) == 93, relativeUnit(at: cursor + 1) == 40 else { return nil }
        cursor += 2
        var depth = 1
        let linkEnd = min(end, cursor + 1024)
        while cursor < linkEnd {
            let mark = units[cursor]
            cursor += 1
            if mark == 41 {
                depth -= 1
                if depth == 0 { return cursor }
            } else if mark == 40 {
                depth += 1
            }
        }
        return nil
    }

    mutating func scanMarkup(output: inout TokenOutput) {
        while index < end {
            let start = index
            if case let .active(.rawHTML(tag), language, previous) = state.embedding {
                let close = rawHTMLClose(for: tag)
                let next = embeddedState(language: language, previous: previous, through: close, output: &output)
                index = close
                state.embedding = close == end ? .active(.rawHTML(tag), language, next) : nil
            } else if state.block != nil {
                scanDelimited(from: start, output: &output)
            } else if state.tag != nil {
                scanTagContents(output: &output)
            } else if unit() == 60 {
                if matchesASCII("<!--") {
                    startDelimited(after: start + 4, terminator: [45, 45, 62], role: .comment, output: &output)
                } else if matchesASCII("<![cdata[") {
                    startDelimited(after: start + 9, terminator: [93, 93, 62], role: .string, output: &output)
                } else {
                    scanTag(output: &output, allowRawHTML: language == .html)
                }
            } else if unit() == 38 {
                index += 1
                while isTagWord(unit()) || unit() == 35 { index += 1 }
                if unit() == 59 {
                    index += 1
                    output.add(start, index, .escape)
                }
            } else {
                index += 1
            }
        }
    }

    private func rawHTMLClose(for tag: HTMLRawTag) -> Int {
        let name: StaticString = tag == .script ? "</script" : "</style"
        let length = name.utf8CodeUnitCount
        var candidate = index
        while candidate < end {
            if units[candidate] == 60, matchesASCII(name, at: candidate) {
                let next = relativeUnit(at: candidate + length)
                if next == 62 || next == 47 || next == 0 || Self.isHorizontalSpace(next) { return candidate }
            }
            candidate += 1
        }
        return end
    }

    private func isTagWord(_ mark: UInt16) -> Bool {
        Self.isWord(mark) || mark == 45 || mark == 58 || mark == 46
    }

    mutating func scanTag(output: inout TokenOutput, allowRawHTML: Bool) {
        let start = index
        index += 1
        let prefix = unit()
        if prefix == 47 || prefix == 33 || prefix == 63 { index += 1 }
        let name = index
        while isTagWord(unit()) { index += 1 }
        guard name < index || unit() == 62 else { return }
        output.add(start, name, .punctuation)
        output.add(name, index, .keyword)
        let tag: HTMLRawTag?
        if allowRawHTML, prefix != 47, prefix != 33, prefix != 63 {
            if index - name == 6, matchesASCII("script", at: name) { tag = .script }
            else if index - name == 5, matchesASCII("style", at: name) { tag = .style }
            else { tag = nil }
        } else {
            tag = nil
        }
        let defaultLanguage: DocumentLanguage? = tag.map { $0 == .script ? .javascript : .css }
        state.tag = LexerTag(rawTag: tag, language: defaultLanguage)
        scanTagContents(output: &output)
    }

    mutating func scanTagContents(output: inout TokenOutput) {
        guard var tag = state.tag else { return }
        while index < end {
            let start = index
            if let quote = tag.quote {
                while index < end, unit() != quote { index += 1 }
                if tag.expectsLanguage, index - start <= 64 {
                    let value = text(from: start, to: index)
                    // Quoted values spanning physical lines contain whitespace.
                    tag.rawValue = tag.rawValue.map { $0 + " " + value } ?? value
                    if tag.rawValue?.utf16.count ?? 0 > 64 { tag.expectsLanguage = false }
                }
                if unit() == quote {
                    index += 1
                    applyRawLanguage(tag.rawValue, to: &tag)
                    tag.quote = nil
                    tag.expectsLanguage = false
                    tag.rawValue = nil
                }
                output.add(start, index, .string)
                continue
            }
            let mark = unit()
            if mark == 62 || (mark == 47 || mark == 63) && unit(1) == 62 {
                index += mark == 62 ? 1 : 2
                output.add(start, index, .punctuation)
                state.tag = nil
                if mark == 62, let rawTag = tag.rawTag {
                    state.embedding = .active(.rawHTML(rawTag), tag.language, LexerLineState())
                }
                return
            }
            if Self.isHorizontalSpace(mark) {
                skipSpace()
                continue
            }
            if mark == 61 {
                index += 1
                output.add(start, index, .operatorToken)
                tag.readingValue = true
                continue
            }
            if tag.readingValue {
                tag.readingValue = false
                if mark == 34 || mark == 39 {
                    tag.quote = mark
                    output.add(start, start + 1, .string)
                    index += 1
                } else {
                    repeat { index += 1 } while index < end && !Self.isHorizontalSpace(unit()) && unit() != 62 &&
                        !(unit() == 47 && unit(1) == 62)
                    if tag.expectsLanguage, index - start <= 64 {
                        applyRawLanguage(text(from: start, to: index), to: &tag)
                    }
                    tag.expectsLanguage = false
                    output.add(start, index, .string)
                }
            } else if isTagWord(mark) {
                repeat { index += 1 } while isTagWord(unit())
                tag.expectsLanguage = tag.rawTag != nil &&
                    ((index - start == 4 && matchesASCII("lang", at: start)) ||
                     (index - start == 4 && matchesASCII("type", at: start)))
                output.add(start, index, .attribute)
            } else {
                index += 1
            }
        }
        state.tag = tag
    }

    private func applyRawLanguage(_ value: String?, to tag: inout LexerTag) {
        guard tag.expectsLanguage, let value else { return }
        let hint = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let language = LanguageDetector.language(forAlias: hint.split(separator: "/").last.map(String.init) ?? hint)
        switch (tag.rawTag, language) {
        case (.script, .javascript), (.script, .typescript), (.script, .json), (.script, .jsonc),
             (.style, .css), (.style, .scss):
            tag.language = language
        default:
            if tag.rawTag == .script && hint == "application/ld+json" { tag.language = .json }
        }
    }

    mutating func scanBuildFile(joinsPrevious: Bool, output: inout TokenOutput) {
        if case let .active(.recipe, embeddedLanguage, previous) = state.embedding {
            if language == .dockerfile || !previous.heredocs.isEmpty || previous.lineContinuation || unit() == 9 {
                if unit() == 9 { index += 1 }
                scanRecipe(language: embeddedLanguage ?? .shell, previous: previous, output: &output)
                return
            }
            state.embedding = nil
        }
        if unit() == 9, language == .makefile || language == .just, !joinsPrevious {
            index += 1
            while unit() == 64 || unit() == 45 || unit() == 43 { index += 1 }
            scanRecipe(language: .shell, previous: .init(), output: &output)
            return
        }

        skipSpace()
        guard index < end else {
            if state.block != nil { scanCode(output: &output) }
            return
        }
        if language == .dockerfile {
            let start = index
            while Self.isLetter(unit()) { index += 1 }
            let count = index - start
            if count > 0, !joinsPrevious {
                output.add(start, index, .keyword)
                if count == 3, matchesASCII("run", at: start) {
                    skipSpace()
                    scanRecipe(language: unit() == 91 ? .json : .shell, previous: .init(), output: &output)
                    return
                }
            }
        } else {
            let start = index
            while Self.isWord(unit()) || unit() == 46 || unit() == 45 || unit() == 47 { index += 1 }
            if index > start {
                let nameEnd = index
                let separator = relativeUnit(at: afterSpace(at: index))
                if separator == 58 || separator == 61 {
                    output.add(start, nameEnd, separator == 58 ? .function : .property)
                } else {
                    index = start
                }
            }
        }
        scanCode(output: &output)
        state.lineContinuation = end > output.lineStart && units[end - 1] == 92
    }

    private mutating func scanRecipe(language: DocumentLanguage, previous: LexerLineState, output: inout TokenOutput) {
        let next = embeddedState(language: language, previous: previous, through: end, output: &output)
        let continued = next.lineContinuation ||
            (language == .json && end > index && units[end - 1] == 92)
        state.embedding = continued || !next.heredocs.isEmpty || !next.modes.isEmpty
            ? .active(.recipe, language, next) : nil
    }

    mutating func scanDiff(output: inout TokenOutput) {
        let role: SyntaxTokenRole
        switch unit() {
        case 43: role = matchesASCII("+++") ? .type : .string
        case 45: role = matchesASCII("---") ? .type : .comment
        case 64: role = .keyword
        case 92: role = .comment
        default:
            guard matchesASCII("diff "), matchesASCII("diff --") || matchesASCII("diff -") else { return }
            role = .keyword
        }
        output.add(index, end, role)
    }
}
