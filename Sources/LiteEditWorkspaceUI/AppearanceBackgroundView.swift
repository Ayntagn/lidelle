import LiteEditPluginAPI
import AppKit

/// Draws flat fills without requiring each view to allocate a layer.
package class AppearanceBackgroundView: NSView {
    package var fillColor: NSColor = .clear { didSet { needsDisplay = true } }
    package var outlineColor: NSColor = .clear { didSet { needsDisplay = true } }
    package var onAppearanceChange: (() -> Void)?

    package convenience init(fillColor: NSColor) {
        self.init(frame: .zero)
        self.fillColor = fillColor
    }

    package override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fillColor.setFill()
            dirtyRect.intersection(bounds).fill(using: .sourceOver)
        }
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
