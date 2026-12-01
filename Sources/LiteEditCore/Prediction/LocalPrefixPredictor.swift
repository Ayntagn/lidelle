import Foundation

package enum LocalPrefixPredictor {
    // Each pass examines at most 32 Ki UTF-16 units from the current file and
    // 16 Ki across open tabs. Exact candidates are found without a full symbol index.
    private static let localWindow = 16_384
    private static let edgeWindow = 8_192
    private static let tabWindow = 2_048
    package static let openTabSampleLimit = 8
    private static let identifierLimit = 128
    private static let matchLimit = 96

    package struct UnloadedTab: Hashable, Sendable {
        package let id: DocumentID
        package let url: URL
    }

    package struct SearchResult {
        package let prediction: InlinePrediction?
        package let unloadedTabs: [UnloadedTab]
    }

    private struct MemberAccess {
        let receiver: String?
    }

    private struct Candidate {
        let suffix: String
        let exact: Bool
        let member: Int
        let local: Bool
        var distance: Int
        var count = 1

        func precedes(_ other: Candidate) -> Bool {
            if exact != other.exact { return exact }
            if member != other.member { return member > other.member }
            if local != other.local { return local }
            let score = min(distance / 96, 80) - min(36, count * 3)
            let otherScore = min(other.distance / 96, 80) - min(36, other.count * 3)
            if score != otherScore { return score < otherScore }
            if distance != other.distance { return distance < other.distance }
            return suffix < other.suffix
        }
    }

    package static func predict(in document: Document, at offset: Int, openDocuments: [Document] = [],
                                allowsClosingDelimiters: Bool = true) -> InlinePrediction? {
        search(in: document, at: offset, openDocuments: openDocuments,
               allowsClosingDelimiters: allowsClosingDelimiters).prediction
    }

    package static func search(in document: Document, at offset: Int, openDocuments: [Document],
                               tabSamples: [UnloadedTab: String] = [:], allowsClosingDelimiters: Bool) -> SearchResult {
        let none = SearchResult(prediction: nil, unloadedTabs: [])
        guard document.isContentLoaded, !document.isAssetPlaceholder, !document.isStreaming else { return none }
        let source = document.content as NSString
        let length = source.length
        guard offset > 0, offset <= length,
              let prefixRange = identifierBefore(offset, in: source),
              permitsSuffix(in: source, at: offset, allowsClosingDelimiters: allowsClosingDelimiters) else { return none }
        let prefix = source.substring(with: prefixRange)
        let memberAccess = receiverRange(before: prefixRange.location, in: source).map { range in
            MemberAccess(receiver: range.length > 0 ? source.substring(with: range) : nil)
        }
        guard memberAccess != nil || prefix.count >= 2 else { return none }

        var candidates: [String: Candidate] = [:]
        for window in windows(length: length, around: offset) {
            collect(in: source, window: window, prefix: prefix, excluding: prefixRange, near: offset,
                    memberAccess: memberAccess, candidates: &candidates)
        }

        // A local exact prefix already outranks all other files, except when a
        // matching receiver on another tab could improve a member suggestion.
        var unloadedTabs: [UnloadedTab] = []
        if !candidates.values.contains(where: { $0.exact && (memberAccess == nil || $0.member == 2) }) {
            for tab in openDocuments.reversed().lazy.filter({
                $0.id != document.id && $0.language == document.language && !$0.isStreaming && !$0.isAssetPlaceholder
            }).prefix(openTabSampleLimit) {
                let content: String
                if tab.isContentLoaded {
                    content = tab.content
                } else if let url = tab.fileURL, url.isFileURL {
                    let unloaded = UnloadedTab(id: tab.id, url: url)
                    guard let sample = tabSamples[unloaded] else { unloadedTabs.append(unloaded); continue }
                    content = sample
                } else {
                    continue
                }
                // Limit the bridge too. The UTF-16 length of a large Unicode
                // buffer can take linear time the first time it is accessed.
                let bytes = content.utf8.prefix(4 * (tabWindow + identifierLimit))
                let text = String(decoding: bytes, as: UTF8.self) as NSString
                collect(in: text, window: NSRange(location: 0, length: min(text.length, tabWindow)), prefix: prefix,
                        excluding: nil, near: nil, memberAccess: memberAccess, candidates: &candidates)
            }
        }

        let suffix = candidates.values.min { $0.precedes($1) }?.suffix ??
            keywordSuffix(for: prefix, language: document.language)
        let prediction = suffix.map {
            InlinePrediction(insertionOffset: offset, prefixRange: prefixRange, text: $0, source: .local,
                             documentID: document.id, revision: document.revision)
        }
        return SearchResult(prediction: prediction, unloadedTabs: unloadedTabs)
    }

    private static func windows(length: Int, around caret: Int) -> [NSRange] {
        if length <= localWindow + 2 * edgeWindow {
            return [NSRange(location: 0, length: caret), NSRange(location: caret, length: length - caret)]
        }
        let start = min(max(0, caret - localWindow / 2), length - localWindow)
        let end = start + localWindow
        return [NSRange(location: start, length: caret - start), NSRange(location: caret, length: end - caret),
                NSRange(location: 0, length: min(start, edgeWindow)),
                NSRange(location: max(end, length - edgeWindow), length: min(length - end, edgeWindow))]
    }

    private static func collect(in text: NSString, window: NSRange, prefix: String, excluding: NSRange?, near caret: Int?,
                                memberAccess: MemberAccess?, candidates: inout [String: Candidate]) {
        let length = text.length
        let backwards = caret.map { NSMaxRange(window) <= $0 } ?? false
        let options: NSString.CompareOptions = backwards ? [.caseInsensitive, .literal, .backwards] : [.caseInsensitive, .literal]
        var search = window
        for _ in 0..<matchLimit {
            guard search.length > 0 else { break }
            let match = text.range(of: prefix, options: options, range: search)
            guard match.location != NSNotFound else { break }
            let suffixStart = NSMaxRange(match)
            if backwards { search.length = match.location - search.location }
            else { search = NSRange(location: suffixStart, length: NSMaxRange(window) - suffixStart) }
            guard match.location != excluding?.location,
                  match.location == 0 || identifierUnit(before: match.location, in: text) == 0 else { continue }

            var end = suffixStart
            while end < length, end - match.location < identifierLimit {
                let advance = identifierUnit(at: end, in: text)
                guard advance > 0 else { break }
                end += advance
            }
            guard end > suffixStart, end - match.location < identifierLimit else { continue }
            let key = text.substring(with: NSRange(location: match.location, length: end - match.location))
            let suffix = text.substring(with: NSRange(location: suffixStart, length: end - suffixStart))
            let exact = text.compare(prefix, options: .literal, range: match) == .orderedSame
            if !backwards { search = NSRange(location: min(end, NSMaxRange(window)), length: max(0, NSMaxRange(window) - end)) }
            let seenAccess = memberAccess == nil ? nil : receiverRange(before: match.location, in: text)
            let affinity: Int
            if let seenAccess {
                affinity = seenAccess.length > 0 && text.substring(with: seenAccess) == memberAccess?.receiver ? 2 : 1
            } else {
                affinity = 0
            }
            let distance = caret.map { abs($0 - match.location) } ?? 0
            let candidate = Candidate(suffix: suffix, exact: exact, member: affinity, local: caret != nil, distance: distance)
            if var current = candidates[key], current.member == affinity, current.local == candidate.local {
                current.count += 1
                current.distance = min(distance, current.distance)
                candidates[key] = current
            } else if candidates[key].map({ candidate.precedes($0) }) ?? true {
                candidates[key] = candidate
            }
        }
    }

    /// An empty range indicates member access without a simple identifier receiver.
    private static func receiverRange(before start: Int, in text: NSString) -> NSRange? {
        guard start > 0 else { return nil }
        let end: Int
        let previous = text.character(at: start - 1)
        if previous == 46 {
            end = start - 1
        } else if start >= 2 && (previous == 62 && text.character(at: start - 2) == 45 ||
                                previous == 58 && text.character(at: start - 2) == 58) {
            end = start - 2
        } else {
            return nil
        }
        return identifierBefore(end, in: text) ?? NSRange(location: end, length: 0)
    }

    private static func permitsSuffix(in text: NSString, at offset: Int, allowsClosingDelimiters: Bool) -> Bool {
        // Trailing whitespace and closer runs are normally tiny. Keep the check
        // bounded even on minified/generated files or unusually long blank runs.
        let limit = min(text.length, offset + 256)
        for index in offset..<limit {
            let unit = text.character(at: index)
            switch unit {
            case 10...13, 0x85, 0x2028, 0x2029: return true
            case 9, 32, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: continue
            case 41, 44, 58, 59, 93, 125:
                if !allowsClosingDelimiters { return false }
            default: return false
            }
        }
        return limit == text.length
    }

    private static func identifierBefore(_ offset: Int, in text: NSString) -> NSRange? {
        var start = offset
        while start > 0, offset - start < identifierLimit {
            let step = identifierUnit(before: start, in: text)
            guard step > 0 else { break }
            start -= step
        }
        guard start < offset, offset - start < identifierLimit,
              !(48...57).contains(text.character(at: start)) else { return nil }
        return NSRange(location: start, length: offset - start)
    }

    private static func identifierUnit(before index: Int, in text: NSString) -> Int {
        let unit = text.character(at: index - 1)
        if (0xDC00...0xDFFF).contains(unit), index > 1 {
            return identifierUnit(at: index - 2, in: text)
        }
        if (0xD800...0xDBFF).contains(unit) { return 0 }
        return identifierUnit(at: index - 1, in: text)
    }

    private static func identifierUnit(at index: Int, in text: NSString) -> Int {
        let unit = text.character(at: index)
        if unit < 128 {
            switch unit {
            case 36, 48...57, 65...90, 95, 97...122: return 1
            default: return 0
            }
        }
        let scalar: UnicodeScalar?
        let width: Int
        if (0xD800...0xDBFF).contains(unit), index + 1 < text.length,
           case let low = text.character(at: index + 1), (0xDC00...0xDFFF).contains(low) {
            scalar = UnicodeScalar(0x10000 + (UInt32(unit) - 0xD800) * 0x400 + UInt32(low) - 0xDC00)
            width = 2
        } else {
            scalar = UnicodeScalar(unit)
            width = 1
        }
        guard let scalar, CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
        else { return 0 }
        return width
    }

    private static func keywordSuffix(for prefix: String, language: DocumentLanguage) -> String? {
        let folded = prefix.lowercased()
        var exact: String?
        var insensitive: String?
        for word in keywords(for: language) where word.utf16.count > prefix.utf16.count {
            if word.hasPrefix(prefix) {
                let suffix = word.dropFirst(prefix.count)
                if exact.map({ suffix.utf8.count < $0.utf8.count }) ?? true { exact = String(suffix) }
            } else if exact == nil, word.lowercased().hasPrefix(folded) {
                let suffix = word.dropFirst(prefix.count)
                if insensitive.map({ suffix.utf8.count < $0.utf8.count }) ?? true { insensitive = String(suffix) }
            }
        }
        return exact ?? insensitive
    }
}
