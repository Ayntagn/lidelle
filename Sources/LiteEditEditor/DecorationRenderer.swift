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
    var palette: ThemePalette?

    init(palette: ThemePalette? = nil) { self.palette = palette }

    init(engine: any SyntaxHighlightingEngine) {
        setSyntaxEngine(engine)
    }

    mutating func setSyntaxEngine(_ engine: any SyntaxHighlightingEngine) {
        setProvider(SyntaxDecorations(engine: engine, palette: palette), for: .syntax)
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

    private func render(in storage: NSTextStorage, range: NSRange, highlights: SyntaxHighlightBatch?) {
        storage.beginEditing()
        defer { storage.endEditing() }
        for layer in EditorDecorationLayer.allCases {
            if let highlights {
                switch layer {
                case .syntax:
                    storage.addAttribute(.foregroundColor, value: palette?.foreground ?? Theme.foreground, range: range)
                    var paintsForeground = false
                    for span in highlights.syntax {
                        // The reset already painted leading plain/variable captures.
                        // Later foreground captures can cover syntax inside interpolations.
                        if !paintsForeground {
                            switch span.role {
                            case .plain, .variable, .punctuation: continue
                            default: paintsForeground = true
                            }
                        }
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
        storage.addAttribute(.foregroundColor, value: palette?.color(for: role) ?? Theme.color(for: role), range: clipped)
    }
}

private struct SyntaxDecorations: EditorDecorationProvider {
    let engine: any SyntaxHighlightingEngine
    let palette: ThemePalette?

    func render(in storage: NSTextStorage, range: NSRange) {
        engine.enumerateTokens(in: storage.string, range: range) { span in
            if span.role == .plain {
                storage.addAttributes([.foregroundColor: palette?.foreground ?? Theme.foreground, .font: Theme.editorFont],
                                      range: span.range)
            } else {
                storage.addAttribute(.foregroundColor, value: palette?.color(for: span.role) ?? Theme.color(for: span.role),
                                     range: span.range)
            }
        }
    }
}
