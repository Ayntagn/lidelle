import LiteEditPluginAPI
import AppKit
import LiteEditCore

/// Hosts the same controls across native glass, material, and opaque presentations.
package final class GlassSurfaceView: NSView {
    package let contentView = NSView()
    package var surfaceMode: GlassSurfaceMode = .chromeGlass {
        didSet { if oldValue != surfaceMode { updateSurface() } }
    }
    package private(set) var isOpaqueSurface = false

    private let material: NSVisualEffectView.Material
    private let blendingMode: NSVisualEffectView.BlendingMode
    private let cornerRadius: CGFloat
    private let reduceTransparency: () -> Bool
    private var host: NSView?
    private var pendingSurfaceUpdate = false
    private var accessibilityObservation: NSObjectProtocol?

    package init(material: NSVisualEffectView.Material = .popover,
         blendingMode: NSVisualEffectView.BlendingMode = .withinWindow,
         cornerRadius: CGFloat = 12,
         reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }) {
        self.material = material
        self.blendingMode = blendingMode
        self.cornerRadius = cornerRadius
        self.reduceTransparency = reduceTransparency
        super.init(frame: .zero)
        updateSurface()
        accessibilityObservation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSurface() }
        }
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let accessibilityObservation {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObservation)
        }
    }

    private func updateSurface() {
        let opaque = surfaceMode == .opaqueEditor || reduceTransparency()
        guard host == nil || opaque != isOpaqueSurface else { return }
        let focus = window.flatMap { FieldEditorFocus.capture(in: $0, within: contentView) }
        if focus?.isComposing == true {
            if !pendingSurfaceUpdate {
                pendingSurfaceUpdate = true
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
                    guard let self else { return }
                    self.pendingSurfaceUpdate = false
                    self.updateSurface()
                }
            }
            return
        }
        contentView.removeFromSuperview()
        host?.removeFromSuperview()
        isOpaqueSurface = opaque

        let surface: NSView
        if opaque {
            let fill = AppearanceBackgroundView(fillColor: .windowBackgroundColor)
            fill.wantsLayer = true
            fill.outlineColor = .separatorColor
            fill.layer?.borderWidth = 1
            fill.layer?.cornerRadius = cornerRadius
            fill.layer?.masksToBounds = true
            pin(contentView, to: fill)
            surface = fill
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            contentView.translatesAutoresizingMaskIntoConstraints = true
            glass.contentView = contentView
            // NSGlassEffectView uses content constraints to establish its interior.
            contentView.translatesAutoresizingMaskIntoConstraints = false
            constrain(contentView, to: glass)
            surface = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = material
            effect.blendingMode = blendingMode
            effect.state = .followsWindowActiveState
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.masksToBounds = true
            pin(contentView, to: effect)
            surface = effect
        }
        host = surface
        pin(surface, to: self)
        if let window { focus?.restore(in: window) }
    }

    private func pin(_ child: NSView, to parent: NSView) {
        parent.addSubview(child)
        constrain(child, to: parent)
    }

    private func constrain(_ child: NSView, to parent: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
        ])
    }
}
