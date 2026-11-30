import Foundation
import LiteEditCore

package struct EditorTextEditGroup {
    package let documentID: DocumentID
    package let revision: Int
    package let edits: [EditorTextEdit]

    package init(documentID: DocumentID, revision: Int, edits: [EditorTextEdit]) {
        self.documentID = documentID
        self.revision = revision
        self.edits = edits
    }
}

package struct EditorTextEdit: Sendable {
    package let range: NSRange
    package let newText: String

    package init(range: NSRange, newText: String) {
        self.range = range
        self.newText = newText
    }

    package static func difference(from old: NSString, to new: NSString) -> EditorTextEdit? {
        let common = min(old.length, new.length)
        var start = 0
        while start < common, old.character(at: start) == new.character(at: start) { start += 1 }
        if start == old.length && start == new.length { return nil }
        if !old.isScalarBoundary(start) || !new.isScalarBoundary(start) { start -= 1 }
        var oldEnd = old.length
        var newEnd = new.length
        while oldEnd > start, newEnd > start, old.character(at: oldEnd - 1) == new.character(at: newEnd - 1) {
            oldEnd -= 1
            newEnd -= 1
        }
        if !old.isScalarBoundary(oldEnd) || !new.isScalarBoundary(newEnd) {
            oldEnd += 1
            newEnd += 1
        }
        return EditorTextEdit(range: NSRange(location: start, length: oldEnd - start),
                              newText: new.substring(with: NSRange(location: start, length: newEnd - start)))
    }

    static func ordered(_ edits: [Self], in text: NSString) -> [Self]? {
        let sorted = edits.enumerated().sorted {
            ($0.element.range.location, $0.offset) < ($1.element.range.location, $1.offset)
        }
        var result: [Self] = []
        for (_, edit) in sorted {
            let range = edit.range
            guard range.fitsUTF16(in: text.length), text.isScalarBoundary(range.location),
                  text.isScalarBoundary(NSMaxRange(range)) else { return nil }
            if let last = result.last {
                guard NSMaxRange(last.range) <= range.location else { return nil }
                // NSTextView expects distinct ranges. Concatenate insertions at the same position in protocol order.
                if last.range.location == range.location {
                    result[result.count - 1] = Self(range: range, newText: last.newText + edit.newText)
                    continue
                }
            }
            result.append(edit)
        }
        return result.filter { !text.substring(with: $0.range).utf16.elementsEqual($0.newText.utf16) }
    }

    static func translate(_ offset: Int, pastInsertions: Bool, through edits: [Self]) -> Int {
        var delta = 0
        for edit in edits {
            let start = edit.range.location
            guard offset >= start else { break }
            if offset == start, edit.range.length == 0, !pastInsertions { break }
            let newLength = edit.newText.utf16.count
            if offset < NSMaxRange(edit.range) {
                return start + delta + min(offset - start, newLength)
            }
            delta += newLength - edit.range.length
        }
        return offset + delta
    }
}

extension NSRange {
    func fitsUTF16(in length: Int) -> Bool {
        location >= 0 && location <= length && self.length >= 0 && self.length <= length - location
    }
}

extension NSString {
    func isScalarBoundary(_ offset: Int) -> Bool {
        offset == length || !(0xDC00...0xDFFF).contains(character(at: offset))
    }
}
