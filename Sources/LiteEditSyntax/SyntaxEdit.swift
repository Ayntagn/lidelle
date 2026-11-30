import Foundation
import LiteEditCore

/// A replacement in the previous and current UTF-16 coordinate spaces.
package struct SyntaxEdit: Sendable {
    package let oldRange: NSRange
    package let newRange: NSRange
    let points: Points?

    package struct Points: Sendable {
        let start: TextPosition
        let oldEnd: TextPosition
        let newEnd: TextPosition

        package init(start: TextPosition, oldEnd: TextPosition, newEnd: TextPosition) {
            self.start = start
            self.oldEnd = oldEnd
            self.newEnd = newEnd
        }
    }

    package init(oldRange: NSRange, newRange: NSRange, points: Points? = nil) {
        self.oldRange = oldRange
        self.newRange = newRange
        self.points = points
    }

    var delta: Int { newRange.length - oldRange.length }

    func translating(_ range: NSRange) -> NSRange {
        if NSMaxRange(range) <= oldRange.location { return range }
        if range.location >= NSMaxRange(oldRange) {
            return NSRange(location: range.location + delta, length: range.length)
        }
        let start = min(range.location, newRange.location)
        let end = max(NSMaxRange(newRange), NSMaxRange(range) + delta)
        return NSRange(location: start, length: end - start)
    }
}

extension NSRange {
    func fits(in length: Int) -> Bool {
        location >= 0 && location <= length && self.length >= 0 && self.length <= length - location
    }
}
