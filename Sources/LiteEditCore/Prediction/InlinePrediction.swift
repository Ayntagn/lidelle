import Foundation

package struct InlinePrediction: Equatable, Sendable {
    package enum Source: Equatable, Sendable { case local, lsp }

    package let insertionOffset: Int
    package let prefixRange: NSRange
    package let text: String
    package let source: Source
    package let documentID: DocumentID
    package let revision: Int

    package init(insertionOffset: Int, prefixRange: NSRange, text: String, source: Source,
                 documentID: DocumentID, revision: Int) {
        self.insertionOffset = insertionOffset
        self.prefixRange = prefixRange
        self.text = text
        self.source = source
        self.documentID = documentID
        self.revision = revision
    }

    /// A single committed insertion grows the existing prefix in the next revision.
    package func consumingPrefix(_ typed: String) -> InlinePrediction? {
        let length = typed.utf16.count
        guard length > 0, length < text.utf16.count, text.utf16.starts(with: typed.utf16) else { return nil }
        return InlinePrediction(insertionOffset: insertionOffset + length,
                                prefixRange: NSRange(location: prefixRange.location, length: prefixRange.length + length),
                                text: String(decoding: text.utf16.dropFirst(length), as: UTF16.self), source: source,
                                documentID: documentID, revision: revision + 1)
    }

    package var nextWordSegment: String {
        var cursor = text.firstIndex(where: { $0 != "_" }) ?? text.endIndex
        guard cursor < text.endIndex else { return text }
        var previous = text[cursor]
        cursor = text.index(after: cursor)
        while cursor < text.endIndex {
            let current = text[cursor]
            let following = text.index(after: cursor)
            if current == "_" || current.isUppercase && (previous.isLowercase || previous.isNumber ||
                previous.isUppercase && following < text.endIndex && text[following].isLowercase) {
                break
            }
            previous = current
            cursor = following
        }
        return String(text[..<cursor])
    }
}
