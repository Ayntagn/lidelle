import Foundation

package enum SyntaxTokenRole: Equatable, Sendable {
    case plain, keyword, string, comment, number, type, function
}

package struct SyntaxTokenSpan: Equatable, Sendable {
    package let range: NSRange
    package let role: SyntaxTokenRole

    package init(range: NSRange, role: SyntaxTokenRole) {
        self.range = range
        self.role = role
    }
}

package protocol SyntaxHighlightingEngine {
    /// Spans arrive in paint order, with overlapping spans overriding earlier ones.
    func enumerateTokens(in text: String, range: NSRange, _ visit: (SyntaxTokenSpan) -> Void)
}
