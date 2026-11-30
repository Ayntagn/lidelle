import LiteEditPluginAPI
import AppKit

/// Keeps layer-backed fills in sync with the view's effective appearance.
package class AppearanceBackgroundView: NSView {
    package var fillColor: NSColor = .clear { didSet { needsDisplay = true } }
    package var outlineColor: NSColor = .clear { didSet { needsDisplay = true } }
    package var onAppearanceChange: (() -> Void)?

    package convenience init(fillColor: NSColor) {
        self.init(frame: .zero)
        self.fillColor = fillColor
        wantsLayer = true
    }

    package override var wantsUpdateLayer: Bool { true }

    package override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
            layer?.borderColor = outlineColor.cgColor
        }
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        onAppearanceChange?()
    }
}
