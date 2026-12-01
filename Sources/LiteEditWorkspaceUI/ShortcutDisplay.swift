import AppKit

package func shortcutDisplay(_ key: String?, modifiers: NSEvent.ModifierFlags) -> String? {
    guard let key, !key.isEmpty else { return nil }
    let symbol: String
    switch key.unicodeScalars.first.map({ Int($0.value) }) {
    case NSLeftArrowFunctionKey: symbol = "←"
    case NSRightArrowFunctionKey: symbol = "→"
    case NSUpArrowFunctionKey: symbol = "↑"
    case NSDownArrowFunctionKey: symbol = "↓"
    case let value? where (NSF1FunctionKey...NSF35FunctionKey).contains(value):
        symbol = "F\(value - NSF1FunctionKey + 1)"
    case 9: symbol = "⇥"
    case 13: symbol = "↩"
    case 32: symbol = "Space"
    default: symbol = key.uppercased()
    }
    let glyphs: [(NSEvent.ModifierFlags, String)] = [(.command, "⌘"), (.option, "⌥"), (.control, "⌃"), (.shift, "⇧")]
    return glyphs.filter { modifiers.contains($0.0) }.map(\.1).joined() + symbol
}
