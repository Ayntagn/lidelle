import LiteEditPluginAPI
import AppKit

package final class ChromeIconButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false

    package init(_ symbol: String, label: String, size: CGFloat = 13) {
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
    package required init?(coder: NSCoder) { fatalError() }

    package func setSymbol(_ symbol: String, size: CGFloat = 13) {
        image = WorkspaceIconBadge(symbol: symbol).image(size: size)
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    package override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    package override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    package override func draw(_ dirtyRect: NSRect) {
        if hovered, isEnabled {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

package final class IconSwitcher: NSView {
    package struct Item {
        package let title: String
        package let symbol: String
        package var selectedSymbol: String? = nil
    }

    package var onSelect: ((Int) -> Void)?
    private let items: [Item]
    private let vertical: Bool
    private var enabled: [Bool]
    private var selected = 0
    private var focused = 0
    private var hovered: Int?
    private var pressed: Int?
    private var tracking: NSTrackingArea?
    private var elements: [ChromeAccessibilityElement]?

    private var itemWidth: CGFloat { vertical ? 28 : 32 }
    private let itemHeight: CGFloat = 26
    private var spacing: CGFloat { vertical ? 2 : 5 }

    package init(items: [Item], label: String, vertical: Bool = false) {
        self.items = items
        self.vertical = vertical
        enabled = Array(repeating: true, count: items.count)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override var isFlipped: Bool { true }
    package override var acceptsFirstResponder: Bool { enabled.contains(true) }
    package override var intrinsicContentSize: NSSize {
        let count = CGFloat(items.count)
        let gaps = CGFloat(max(0, items.count - 1)) * spacing
        return NSSize(width: vertical ? itemWidth : itemWidth * count + gaps,
                      height: vertical ? itemHeight * count + gaps : itemHeight)
    }

    private func frame(at index: Int) -> NSRect {
        let offset = CGFloat(index)
        return NSRect(x: vertical ? bounds.midX - itemWidth / 2 : bounds.minX + offset * (itemWidth + spacing),
                      y: vertical ? bounds.minY + offset * (itemHeight + spacing) : bounds.midY - itemHeight / 2,
                      width: itemWidth, height: itemHeight)
    }

    private func index(at point: NSPoint) -> Int? { items.indices.first { frame(at: $0).contains(point) } }

    package func select(_ index: Int, moveFocus: Bool = false) {
        guard items.indices.contains(index) else { return }
        elements?[selected].setAccessibilityValue(0)
        selected = index
        focused = index
        elements?[index].setAccessibilityValue(1)
        if moveFocus { window?.makeFirstResponder(self) }
        needsDisplay = true
    }

    package func setEnabled(_ enabled: Bool, at index: Int) {
        self.enabled[index] = enabled
        elements?[index].setAccessibilityEnabled(enabled)
        if !self.enabled[focused], let next = self.enabled.firstIndex(of: true) { focused = next }
        needsDisplay = true
    }

    package override func layout() {
        super.layout()
        removeAllToolTips()
        for index in items.indices {
            let frame = frame(at: index)
            addToolTip(frame, owner: self, userData: nil)
            elements?[index].frameInHost = frame
        }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                    userData: UnsafeMutableRawPointer?) -> String {
        index(at: point).map { items[$0].title } ?? ""
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    package override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    package override func mouseExited(with event: NSEvent) { hovered = nil; needsDisplay = true }
    package override func mouseMoved(with event: NSEvent) {
        let index = index(at: convert(event.locationInWindow, from: nil))
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
    }
    package override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    package override func mouseDown(with event: NSEvent) {
        pressed = index(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }
    package override func mouseUp(with event: NSEvent) {
        defer { pressed = nil; needsDisplay = true }
        guard let pressed, pressed == index(at: convert(event.locationInWindow, from: nil)) else { return }
        activate(pressed)
    }

    package override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    package override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    package override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 48, flags.isEmpty || flags == .shift {
            if flags.isEmpty { window?.selectNextKeyView(self) }
            else { window?.selectPreviousKeyView(self) }
            return
        }
        guard flags.isEmpty else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 36, 49, 76: activate(focused)
        case 123, 126: move(by: -1)
        case 124, 125: move(by: 1)
        default: super.keyDown(with: event)
        }
    }

    private func move(by step: Int) {
        guard !items.isEmpty else { return }
        for distance in 1...items.count {
            let index = (focused + items.count + distance * step) % items.count
            if enabled[index] { activate(index); return }
        }
    }

    private func activate(_ index: Int) {
        guard items.indices.contains(index), enabled[index] else { return }
        focused = index
        needsDisplay = true
        onSelect?(index)
    }

    package override func draw(_ dirtyRect: NSRect) {
        for (index, item) in items.enumerated() {
            let frame = frame(at: index)
            guard dirtyRect.intersects(frame) else { continue }
            let active = selected == index
            let pill = frame.insetBy(dx: 2, dy: 2)
            if active { ChromeDrawing.drawActivePill(in: pill) }
            if enabled[index], hovered == index { ChromeDrawing.drawHighlight(in: pill, pressed: pressed == index) }
            let color: NSColor = enabled[index] ? (active ? .controlAccentColor : .secondaryLabelColor) : .disabledControlTextColor
            ChromeDrawing.drawIcon(.init(symbol: active ? item.selectedSymbol ?? item.symbol : item.symbol, color: color),
                                   size: 13, in: frame)
            if focused == index, window?.firstResponder === self { ChromeDrawing.drawFocus(in: frame) }
        }
    }

    package override func accessibilityChildren() -> [Any]? {
        if let elements { return elements }
        let children = items.indices.map { index in
            let element = ChromeAccessibilityElement(role: .radioButton, host: self)
            element.setAccessibilityLabel(items[index].title)
            element.setAccessibilityValue(index == selected ? 1 : 0)
            element.setAccessibilityEnabled(enabled[index])
            element.frameInHost = frame(at: index)
            element.press = { [weak self] in
                guard let self, self.enabled[index] else { return false }
                self.activate(index)
                return true
            }
            element.hasFocus = { [weak self] in
                guard let self else { return false }
                return self.window?.firstResponder === self && self.focused == index
            }
            element.takeFocus = { [weak self] in
                guard let self, self.enabled[index] else { return }
                self.focused = index
                self.window?.makeFirstResponder(self)
                self.needsDisplay = true
            }
            return element
        }
        elements = children
        return children
    }

    package override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window, let index = index(at: convert(window.convertPoint(fromScreen: point), from: nil)) else { return self }
        return accessibilityChildren()?[index]
    }
}
