import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditLSP

@MainActor
package final class SignatureHelpPanel: NSPanel {
    private let surface = GlassSurfaceView(material: .popover, blendingMode: .behindWindow, cornerRadius: 10)
    private let signature = NSTextField(wrappingLabelWithString: "")

    package var surfaceMode: GlassSurfaceMode {
        get { surface.surfaceMode }
        set { surface.surfaceMode = newValue }
    }

    package var renderedSignature: NSAttributedString { signature.attributedStringValue }

    package init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        hidesOnDeactivate = true
        contentView = surface
        signature.maximumNumberOfLines = 5
        signature.lineBreakMode = .byTruncatingTail
        signature.setAccessibilityLabel(L10n.text("Signature Help"))
        signature.translatesAutoresizingMaskIntoConstraints = false
        let content = surface.contentView
        content.addSubview(signature)
        NSLayoutConstraint.activate([
            signature.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            signature.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            signature.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            signature.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])
    }

    package override var canBecomeKey: Bool { false }
    package override var canBecomeMain: Bool { false }

    package func show(_ help: LSPSignatureHelp, in window: NSWindow, at caret: NSRect) {
        guard let selected = help.selectedSignature, !selected.label.isEmpty else { dismiss(); return }
        let text = NSMutableAttributedString(string: selected.label, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor,
        ])
        if let range = help.activeParameterRange {
            text.addAttributes([
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
                .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.20),
            ], range: range)
        }
        signature.attributedStringValue = text
        let visible = window.screen?.visibleFrame ?? window.frame
        let measuredWidth = ceil(text.size().width)
        let width = min(max(24, visible.width - 8), min(580, max(122, measuredWidth + 26)))
        let body = text.boundingRect(with: NSSize(width: width - 24, height: 400),
                                     options: [.usesFontLeading, .usesLineFragmentOrigin])
        let height = min(112, max(31, ceil(body.height) + 18))
        let x = min(max(visible.minX + 4, caret.minX), visible.maxX - width - 4)
        let y = caret.maxY + 6 + height < visible.maxY ? caret.maxY + 6 : caret.minY - 6 - height
        appearanceSource = window
        setFrame(NSRect(x: x, y: max(visible.minY + 4, y), width: width, height: height), display: true)
        if parent !== window { window.addChildWindow(self, ordered: .above) }
        orderFront(nil)
    }

    package func dismiss() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

package enum SignatureCallScope {
    /// Finds the innermost unmatched call delimiter near the caret. Quotes and
    /// comment delimiters keep quoted parentheses out of the nesting state.
    package static func opener(in content: String, before offset: Int) -> Int? {
        let text = content as NSString
        guard offset > 0, offset <= text.length else { return nil }
        let minimum = max(0, offset - 8_192)
        var cursor = minimum == 0 ? 0 : NSMaxRange(text.lineRange(for: NSRange(location: minimum, length: 0)))
        var parentheses: [Int] = []
        var quote: UInt16?
        var comment = false
        while cursor < offset {
            let character = text.character(at: cursor)
            let next = cursor + 1 < offset ? text.character(at: cursor + 1) : nil
            if comment {
                if character == 42, next == 47 { comment = false; cursor += 1 }
            } else if let delimiter = quote {
                if character == 92 { cursor += 1 }
                else if character == delimiter { quote = nil }
            } else {
                switch (character, next) {
                case (47, 42): comment = true; cursor += 1
                case (47, 47): cursor = NSMaxRange(text.lineRange(for: NSRange(location: cursor, length: 0))); continue
                case (34, _), (39, _), (96, _): quote = character
                case (40, _): parentheses.append(cursor)
                case (41, _): _ = parentheses.popLast()
                default: break
                }
            }
            cursor += 1
        }
        return parentheses.last
    }
}
