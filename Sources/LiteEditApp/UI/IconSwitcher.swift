import AppKit

final class ChromeIconButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false

    init(_ symbol: String, label: String, size: CGFloat = 13) {
        super.init(frame: .zero)
        setSymbol(symbol, size: size)
        imagePosition = .imageOnly
        isBordered = false
        bezelStyle = .inline
        contentTintColor = .secondaryLabelColor
        toolTip = label
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ symbol: String, size: CGFloat = 13) {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if hovered, isEnabled {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

final class IconSwitcher: NSStackView {
    struct Item {
        let title: String
        let symbol: String
        var selectedSymbol: String? = nil
    }

    var onSelect: ((Int) -> Void)?
    private let items: [Item]
    private let buttons: [ChromeIconButton]

    init(items: [Item], label: String, vertical: Bool = false) {
        self.items = items
        buttons = items.map { ChromeIconButton($0.symbol, label: $0.title) }
        super.init(frame: .zero)
        orientation = vertical ? .vertical : .horizontal
        alignment = vertical ? .centerX : .centerY
        spacing = vertical ? 2 : 5
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(label)
        for (index, button) in buttons.enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(press(_:))
            button.setAccessibilityRole(.radioButton)
            addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: vertical ? 28 : 32).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        }
        select(0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func select(_ index: Int) {
        for (offset, button) in buttons.enumerated() {
            let item = items[offset]
            let selected = offset == index
            button.setSymbol(selected ? item.selectedSymbol ?? item.symbol : item.symbol)
            button.contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
            button.setAccessibilityValue(selected ? 1 : 0)
        }
    }

    func setEnabled(_ enabled: Bool, at index: Int) {
        buttons[index].isEnabled = enabled
    }

    @objc private func press(_ button: NSButton) { onSelect?(button.tag) }
}
