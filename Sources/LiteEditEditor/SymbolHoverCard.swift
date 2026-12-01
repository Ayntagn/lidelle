import AppKit
import LiteEditCore
import LiteEditSyntax

package struct EditorHoverTarget: Equatable, Sendable {
    package let url: URL
    package let utf16Range: NSRange
    package let line: Int
    package let preview: String
    package let navigationRange: NavigationRange

    package init(url: URL, utf16Range: NSRange, line: Int, preview: String, navigationRange: NavigationRange) {
        self.url = url
        self.utf16Range = utf16Range
        self.line = line
        self.preview = preview
        self.navigationRange = navigationRange
    }
}

package struct EditorHoverInfo: Equatable, Sendable {
    package var signature: String?
    package var symbolKind: SyntaxDocumentSymbol.Kind?
    package var documentation: String?
    package var locationSummary: String?
    package var diagnostics: [String]
    package var definitionLocations: [EditorHoverTarget]

    package init(signature: String? = nil, symbolKind: SyntaxDocumentSymbol.Kind? = nil, documentation: String? = nil,
                 locationSummary: String? = nil, diagnostics: [String] = [], definitionLocations: [EditorHoverTarget] = []) {
        self.signature = signature
        self.symbolKind = symbolKind
        self.documentation = documentation
        self.locationSummary = locationSummary
        self.diagnostics = diagnostics
        self.definitionLocations = definitionLocations
    }

    package var isEmpty: Bool {
        signature == nil && documentation == nil && diagnostics.isEmpty && definitionLocations.isEmpty
    }
}

package struct EditorHoverRequest: Sendable {
    package let document: Document
    package let offset: Int
    package let reference: LocalSymbolHoverResolver.Reference?
    package let diagnostics: [String]
    package let isPassive: Bool
}

@MainActor
package struct EditorHoverPresentation {
    package let info: EditorHoverInfo
    let icon: NSImage?
    let goTitle: String
    let peekTitle: String
    let onGoToDefinition: ((EditorHoverTarget) -> Void)?
    let onPeekDefinition: (([EditorHoverTarget], NSView) -> Void)?

    package init(info: EditorHoverInfo, icon: NSImage? = nil, goTitle: String = "Go to Definition", peekTitle: String = "Peek",
                 onGoToDefinition: ((EditorHoverTarget) -> Void)? = nil,
                 onPeekDefinition: (([EditorHoverTarget], NSView) -> Void)? = nil) {
        self.info = info
        self.icon = icon
        self.goTitle = goTitle
        self.peekTitle = peekTitle
        self.onGoToDefinition = onGoToDefinition
        self.onPeekDefinition = onPeekDefinition
    }
}

@MainActor
final class SymbolHoverCard: NSView {
    private var pointerTracking: NSTrackingArea?
    var onPointerInside: ((Bool) -> Void)?
    var onCancel: (() -> Void)?
    override var isFlipped: Bool { true }

    init(_ presentation: EditorHoverPresentation, language: DocumentLanguage,
         jump: (() -> Void)?, peek: (() -> Void)?) {
        super.init(frame: .zero)
        let info = presentation.info
        let width: CGFloat = 460
        let padding: CGFloat = 12
        let bodyWidth = width - 2 * padding
        let maxHeight: CGFloat = 280
        var y = padding

        if let signature = info.signature, !signature.isEmpty {
            let text = NSMutableAttributedString(string: signature, attributes: [
                .font: Theme.editorFont, .foregroundColor: NSColor.labelColor,
            ])
            RegexSyntaxEngine.cached(for: language).enumerateTokens(in: signature, range: NSRange(location: 0, length: text.length)) {
                guard $0.role != .plain && $0.role != .variable && $0.role != .punctuation else { return }
                text.addAttribute(.foregroundColor, value: Theme.color(for: $0.role), range: $0.range)
            }
            let signatureX = padding + (presentation.icon == nil ? 0 : 21)
            let signatureWidth = width - signatureX - padding
            let height = max(16, min(114, ceil(text.boundingRect(
                with: NSSize(width: signatureWidth, height: 114), options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height)))
            let label = NSTextField(wrappingLabelWithString: "")
            label.attributedStringValue = text
            label.maximumNumberOfLines = 6
            label.lineBreakMode = .byTruncatingTail
            label.frame = NSRect(x: signatureX, y: y, width: signatureWidth, height: height)
            addSubview(label)
            if let icon = presentation.icon {
                let badge = NSImageView(image: icon)
                badge.frame = NSRect(x: padding, y: y + 1, width: 14, height: 14)
                badge.contentTintColor = .secondaryLabelColor
                addSubview(badge)
            }
            y += height + 6
        }

        if let location = info.locationSummary {
            let label = NSTextField(labelWithString: location)
            label.font = Theme.uiFontSmall
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.frame = NSRect(x: padding, y: y, width: bodyWidth, height: 15)
            addSubview(label)
            y += 20
        }

        let hasActions = jump != nil || peek != nil
        let actionsHeight: CGFloat = hasActions ? 36 : 0
        let documentation = ([info.documentation].compactMap { $0 } + info.diagnostics).joined(separator: "\n\n")
        if !documentation.isEmpty {
            let font = Theme.uiFont
            let measured = (documentation as NSString).boundingRect(
                with: NSSize(width: bodyWidth, height: 6_000), options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            let height = min(maxHeight - y - padding - actionsHeight, max(18, ceil(measured.height) + 2))
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: padding, y: y, width: bodyWidth, height: height)
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = measured.height > height
            scroll.autohidesScrollers = true
            if let body = scroll.documentView as? NSTextView {
                body.isEditable = false
                body.isSelectable = true
                body.drawsBackground = false
                body.font = font
                body.textColor = .labelColor
                body.textContainerInset = .zero
                body.textContainer?.lineFragmentPadding = 0
                body.string = documentation
            }
            addSubview(scroll)
            y += height
        }

        if hasActions {
            let separator = NSBox(frame: NSRect(x: padding, y: y + 7, width: bodyWidth, height: 1))
            separator.boxType = .separator
            addSubview(separator)
            var x = padding
            for (title, action) in [(presentation.goTitle, jump), (presentation.peekTitle, peek)] {
                guard let action else { continue }
                let button = HoverActionButton(title: title, invoke: action)
                button.frame.origin = NSPoint(x: x, y: y + 12)
                addSubview(button)
                x += button.frame.width + 8
            }
            y += actionsHeight
        }

        frame.size = NSSize(width: width, height: max(42, y + padding))
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard pointerTracking == nil else { return }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        pointerTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { onPointerInside?(true) }
    override func mouseMoved(with event: NSEvent) { onPointerInside?(true) }
    override func mouseExited(with event: NSEvent) { onPointerInside?(false) }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
private final class HoverActionButton: NSButton {
    private let invoke: () -> Void

    init(title: String, invoke: @escaping () -> Void) {
        self.invoke = invoke
        super.init(frame: .zero)
        self.title = title
        controlSize = .small
        bezelStyle = .rounded
        target = self
        action = #selector(performAction)
        sizeToFit()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func performAction() { invoke() }
}
