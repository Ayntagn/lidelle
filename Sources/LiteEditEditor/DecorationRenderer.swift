import AppKit
import LiteEditSyntax

enum EditorDecorationLayer: CaseIterable {
    case syntax, semantic, diagnostics, inlayHints
}

@MainActor
protocol EditorDecorationProvider {
    func render(in storage: NSTextStorage, range: NSRange)
}

@MainActor
struct DecorationRenderer {
    private var layers: [EditorDecorationLayer: any EditorDecorationProvider] = [:]

    init(engine: any SyntaxHighlightingEngine) {
        setSyntaxEngine(engine)
    }

    mutating func setSyntaxEngine(_ engine: any SyntaxHighlightingEngine) {
        setProvider(SyntaxDecorations(engine: engine), for: .syntax)
    }

    mutating func setProvider(_ provider: (any EditorDecorationProvider)?, for layer: EditorDecorationLayer) {
        layers[layer] = provider
    }

    func render(in storage: NSTextStorage, range: NSRange) {
        storage.beginEditing()
        for layer in EditorDecorationLayer.allCases {
            layers[layer]?.render(in: storage, range: range)
        }
        storage.endEditing()
    }
}

private struct SyntaxDecorations: EditorDecorationProvider {
    let engine: any SyntaxHighlightingEngine

    func render(in storage: NSTextStorage, range: NSRange) {
        engine.enumerateTokens(in: storage.string, range: range) { span in
            if span.role == .plain {
                storage.addAttributes([.foregroundColor: Theme.foreground, .font: Theme.editorFont], range: span.range)
            } else {
                storage.addAttribute(.foregroundColor, value: color(for: span.role), range: span.range)
            }
        }
    }

    private func color(for role: SyntaxTokenRole) -> NSColor {
        switch role {
        case .plain: return Theme.foreground
        case .keyword: return Theme.keyword
        case .string: return Theme.string
        case .comment: return Theme.comment
        case .number: return Theme.number
        case .type: return Theme.type
        case .function: return Theme.function
        }
    }
}
