import AppKit
import LiteEditSyntax

package enum EditorDecorationLayer: CaseIterable {
    case syntax, semantic, diagnostics, inlayHints
}

@MainActor
package protocol EditorDecorationProvider {
    func render(in storage: NSTextStorage, range: NSRange)
}

@MainActor
struct DecorationRenderer {
    private var layers: [EditorDecorationLayer: any EditorDecorationProvider] = [:]

    init() {}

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
        render(in: storage, range: range, highlights: nil)
    }

    func render(in storage: NSTextStorage, highlights: SyntaxHighlightBatch, within viewport: NSRange? = nil) {
        let range = viewport.map { NSIntersectionRange(highlights.range, $0) } ?? highlights.range
        guard range.length > 0 else { return }
        render(in: storage, range: range, highlights: highlights)
    }

    func renderDiagnostics(_ diagnostics: [EditorDiagnostic], in storage: NSTextStorage, replacingExisting: Bool) {
        DiagnosticDecorations.render(diagnostics, in: storage, replacingExisting: replacingExisting)
    }

    private func render(in storage: NSTextStorage, range: NSRange, highlights: SyntaxHighlightBatch?) {
        storage.beginEditing()
        defer { storage.endEditing() }
        for layer in EditorDecorationLayer.allCases {
            if let highlights {
                switch layer {
                case .syntax:
                    storage.addAttribute(.foregroundColor, value: Theme.foreground, range: range)
                    for span in highlights.syntax {
                        paint(span.role, span.range, within: range, in: storage)
                    }
                case .semantic:
                    for span in highlights.semantic {
                        paint(span.role, span.range, within: range, in: storage)
                    }
                case .diagnostics, .inlayHints: break
                }
            }
            layers[layer]?.render(in: storage, range: range)
        }
    }

    private func paint(_ role: SyntaxTokenRole, _ span: NSRange, within range: NSRange, in storage: NSTextStorage) {
        let clipped = NSIntersectionRange(span, range)
        guard clipped.length > 0 else { return }
        storage.addAttribute(.foregroundColor, value: Theme.color(for: role), range: clipped)
    }
}

private struct SyntaxDecorations: EditorDecorationProvider {
    let engine: any SyntaxHighlightingEngine

    func render(in storage: NSTextStorage, range: NSRange) {
        engine.enumerateTokens(in: storage.string, range: range) { span in
            if span.role == .plain {
                storage.addAttributes([.foregroundColor: Theme.foreground, .font: Theme.editorFont], range: span.range)
            } else {
                storage.addAttribute(.foregroundColor, value: Theme.color(for: span.role), range: span.range)
            }
        }
    }
}
