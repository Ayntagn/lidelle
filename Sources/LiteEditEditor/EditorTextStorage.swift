import AppKit

/// Reading a foreground attribute must not force AppKit to repair fonts and
/// paragraphs for an entire unlaid-out document. TextKit still validates its
/// layout attributes through the ordinary NSTextStorage accessors.
final class EditorTextStorage: NSTextStorage {
    private let backing: NSMutableAttributedString
    private var textSnapshot: String?

    init(_ text: String, attributes: [NSAttributedString.Key: Any]) {
        backing = NSMutableAttributedString(string: text, attributes: attributes)
        textSnapshot = text
        super.init()
        if !text.isEmpty { invalidateAttributes(in: NSRange(location: 0, length: backing.length)) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @available(*, unavailable)
    required init?(pasteboardPropertyList: Any, ofType: NSPasteboard.PasteboardType) { fatalError() }

    override var string: String {
        if let textSnapshot { return textSnapshot }
        // TextKit reads the text repeatedly while laying out a glyph range.
        // Bridge the backing string once for the whole character revision.
        let text = backing.string
        textSnapshot = text
        return text
    }
    override var length: Int { backing.length }
    override var fixesAttributesLazily: Bool { true }

    func releaseTextSnapshot() { textSnapshot = nil }

    override func attributes(at location: Int, effectiveRange: NSRangePointer?) -> [NSAttributedString.Key: Any] {
        ensureAttributesAreFixed(in: NSRange(location: location, length: 1))
        return backing.attributes(at: location, effectiveRange: effectiveRange)
    }

    override func replaceCharacters(in range: NSRange, with text: String) {
        let delta = text.utf16.count - range.length
        backing.replaceCharacters(in: range, with: text)
        textSnapshot = nil
        edited(.editedCharacters, range: range, changeInLength: delta)
    }

    override func setAttributes(_ attributes: [NSAttributedString.Key: Any]?, range: NSRange) {
        backing.setAttributes(attributes, range: range)
        edited(.editedAttributes, range: range, changeInLength: 0)
    }

    override func addAttribute(_ key: NSAttributedString.Key, value: Any, range: NSRange) {
        backing.addAttribute(key, value: value, range: range)
        edited(.editedAttributes, range: range, changeInLength: 0)
    }

    override func addAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
        backing.addAttributes(attributes, range: range)
        edited(.editedAttributes, range: range, changeInLength: 0)
    }

    func foregroundColor(at offset: Int, effectiveRange: NSRangePointer) -> NSColor? {
        backing.attribute(.foregroundColor, at: offset, effectiveRange: effectiveRange) as? NSColor
    }

    func applyForegroundDiff(_ compare: (_ write: (NSColor, NSRange) -> Void) -> Void) {
        var start = length
        var end = 0
        compare { color, range in
            backing.addAttribute(.foregroundColor, value: color, range: range)
            start = min(start, range.location)
            end = max(end, NSMaxRange(range))
        }
        if start < end {
            edited(.editedAttributes, range: NSRange(location: start, length: end - start), changeInLength: 0)
        }
    }
}
