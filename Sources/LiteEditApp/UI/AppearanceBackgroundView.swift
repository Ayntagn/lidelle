import AppKit

/// Keeps layer-backed fills in sync with the view's effective appearance.
class AppearanceBackgroundView: NSView {
    var fillColor: NSColor = .clear { didSet { needsDisplay = true } }
    var outlineColor: NSColor = .clear { didSet { needsDisplay = true } }
    var onAppearanceChange: (() -> Void)?

    convenience init(fillColor: NSColor) {
        self.init(frame: .zero)
        self.fillColor = fillColor
        wantsLayer = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
            layer?.borderColor = outlineColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        onAppearanceChange?()
    }
}
