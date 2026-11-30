import LiteEditCore

package func documentSymbolIcon(_ kind: Int) -> String {
    switch kind {
    case 5, 11, 23: return "cube"
    case 6, 9, 12: return "function"
    case 7, 8, 13, 14: return "textformat"
    default: return "circle"
    }
}

package nonisolated func documentSymbol(containing cursor: NavigationPosition, in symbols: [DocumentSymbol]) -> DocumentSymbol? {
    for symbol in symbols where symbol.range.start <= cursor && cursor < symbol.range.end {
        return documentSymbol(containing: cursor, in: symbol.children ?? []) ?? symbol
    }
    return nil
}

