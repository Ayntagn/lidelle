import AppKit
import LiteEditCore

struct EditorViewportWhitespace: Equatable {
    var showsGuides = true
    var mode: InvisibleCharactersMode = .off
    var indentWidth = 4
    var tabWidth = 4

    func indentation(in text: NSString, line: NSRange) -> Int {
        var columns = 0
        for offset in line.location..<NSMaxRange(line) {
            if columns >= 256 { return columns }
            switch text.character(at: offset) {
            case 32: columns += 1
            case 9: columns += tabWidth - columns % tabWidth
            default: return columns
            }
        }
        return columns
    }

    func marks(in text: NSString, fragment: NSRange, line: NSRange, selections: IndexSet,
               _ visit: (Int, UInt16) -> Void) {
        guard mode != .off, fragment.length > 0 else { return }
        let upper = min(NSMaxRange(fragment), fragment.location + 1_024)
        var lower = fragment.location
        if mode == .trailing {
            var end = NSMaxRange(line)
            while end > line.location, [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
            var trailing = end
            while trailing > line.location, trailing > end - 1_024 {
                let unit = text.character(at: trailing - 1)
                guard unit == 32 || unit == 9 else { break }
                trailing -= 1
            }
            // End-of-line marks belong to All and Selection.
            guard max(lower, trailing) < min(upper, end) else { return }
            for offset in max(lower, trailing)..<min(upper, end) { visit(offset, text.character(at: offset)) }
            return
        }
        if mode == .selection {
            guard let first = selections.integerGreaterThanOrEqualTo(lower), first < upper else { return }
            lower = first
        }
        for offset in lower..<upper {
            if mode == .selection && !selections.contains(offset) { continue }
            let unit = text.character(at: offset)
            if unit == 32 || unit == 9 || unit == 10 { visit(offset, unit) }
            if unit == 13, offset + 1 == text.length || text.character(at: offset + 1) != 10 { visit(offset, unit) }
        }
    }
}

extension EditorViewController {
    func configureWhitespace() {
        let configuration = EditorViewportWhitespace(showsGuides: aidEnabled(.indentGuides),
                                                      mode: settings?.invisibleCharactersMode ?? .off,
                                                      indentWidth: textSettings.indentWidth,
                                                      tabWidth: textSettings.tabWidth)
        (textView as? EditorTextView)?.whitespace = configuration
    }
}
