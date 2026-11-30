import AppKit
import LiteEditEditor
import LiteEditCore

@MainActor
protocol TabBarViewDelegate: AnyObject {
    func tabBarDidSelectTab(id: TabID)
    func tabBarDidCloseTab(id: TabID)
}

enum TabID: Hashable {
    case document(DocumentID)
    case diff
}

struct TabItem: Equatable {
    let id: TabID
    let title: String
    let isModified: Bool
    let iconName: String

    init(id: TabID, title: String, isModified: Bool, iconName: String = "doc.text") {
        self.id = id
        self.title = title
        self.isModified = isModified
        self.iconName = iconName
    }
}

final class TabBarView: AppearanceBackgroundView {
    weak var delegate: TabBarViewDelegate?

    private(set) var tabs: [TabItem] = []
    private var indices: [TabID: Int] = [:]
    private var items: [TabStripItemView] = []
    private var selectedID: TabID?
    private let scroll = NSScrollView()
    private let track = NSView()
    private let bottomBorder = AppearanceBackgroundView(fillColor: .separatorColor)
    private let minimumTabWidth: CGFloat = 94
    private let maximumTabWidth: CGFloat = 180

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fillColor = .windowBackgroundColor
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = track
        addSubview(bottomBorder)
        addSubview(scroll)
        setAccessibilityRole(.tabGroup)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func tabView(for id: TabID) -> TabStripItemView? {
        indices[id].map { items[$0] }
    }

    func setTabs(_ newTabs: [TabItem], selectedID: TabID?) {
        self.selectedID = selectedID
        if tabs.map(\.id) != newTabs.map(\.id) {
            items.forEach { $0.removeFromSuperview() }
            indices = Dictionary(uniqueKeysWithValues: newTabs.enumerated().map { ($0.element.id, $0.offset) })
            items = newTabs.map { tab in
                let view = TabStripItemView(item: tab)
                view.onSelect = { [weak self] in self?.delegate?.tabBarDidSelectTab(id: tab.id) }
                view.onClose = { [weak self] in self?.delegate?.tabBarDidCloseTab(id: tab.id) }
                track.addSubview(view)
                return view
            }
            needsLayout = true
        } else {
            for (index, tab) in newTabs.enumerated() where tab != tabs[index] { items[index].update(tab) }
        }
        tabs = newTabs
        for (tab, view) in zip(tabs, items) { view.setSelected(tab.id == selectedID) }
        revealSelectedTab()
    }

    func selectTab(id: TabID?) {
        guard id != selectedID else { return }
        if let selectedID { tabView(for: selectedID)?.setSelected(false) }
        selectedID = id
        if let id { tabView(for: id)?.setSelected(true) }
        if !needsLayout { revealSelectedTab() }
    }

    func updateTab(_ item: TabItem) {
        guard let index = indices[item.id], tabs[index] != item else { return }
        tabs[index] = item
        items[index].update(item)
    }

    override func layout() {
        super.layout()
        bottomBorder.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        scroll.frame = bounds
        let width = min(maximumTabWidth, max(minimumTabWidth, floor(bounds.width / CGFloat(max(1, items.count)))))
        track.frame = NSRect(x: 0, y: 0, width: CGFloat(items.count) * width, height: bounds.height)
        for (index, item) in items.enumerated() {
            item.frame = NSRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
        }
        revealSelectedTab()
    }

    private func revealSelectedTab() {
        guard let selectedID, let item = tabView(for: selectedID), !item.frame.isEmpty else { return }
        track.scrollToVisible(item.frame)
    }
}

final class TabStripItemView: AppearanceBackgroundView {
    let selectButton = NSButton(title: "", target: nil, action: nil)
    let closeButton: NSButton = TabCloseButton()
    let modifiedIndicator = AppearanceBackgroundView(fillColor: .secondaryLabelColor)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let edge = AppearanceBackgroundView(fillColor: .separatorColor)
    private let bottom = AppearanceBackgroundView(fillColor: .separatorColor)
    private(set) var isSelected = false
    private var isHovered = false
    private var tracking: NSTrackingArea?
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?

    init(item: TabItem) {
        super.init(frame: .zero)
        wantsLayer = true

        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setAccessibilityElement(false)
        icon.setAccessibilityElement(false)

        selectButton.isBordered = false
        selectButton.target = self
        selectButton.action = #selector(selectTab)
        selectButton.setAccessibilityRole(.radioButton)
        closeButton.target = self
        closeButton.action = #selector(closeTab)
        modifiedIndicator.layer?.cornerRadius = 2.5

        for child in [icon, label, modifiedIndicator, edge, bottom, selectButton, closeButton] { addSubview(child) }
        update(item)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: TabItem) {
        label.stringValue = item.title
        let iconName = item.id == .diff ? "arrow.left.arrow.right" : item.iconName
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        icon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        toolTip = item.title
        selectButton.setAccessibilityLabel(item.isModified ? "\(item.title), modified" : item.title)
        closeButton.setAccessibilityLabel("Close \(item.title)")
        modifiedIndicator.isHidden = !item.isModified
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        selectButton.setAccessibilityValue(selected ? 1 : 0)
        updateAppearance()
    }

    private func updateAppearance() {
        fillColor = isSelected ? Theme.background : .windowBackgroundColor
        label.textColor = isSelected ? .labelColor : .secondaryLabelColor
        label.font = .systemFont(ofSize: 12, weight: isSelected ? .medium : .regular)
        bottom.isHidden = isSelected
        closeButton.isHidden = !(isSelected || isHovered)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        let center = bounds.midY
        icon.frame = NSRect(x: 9, y: center - 7, width: 14, height: 14)
        label.frame = NSRect(x: 28, y: center - 8, width: max(0, bounds.width - 62), height: 16)
        modifiedIndicator.frame = NSRect(x: bounds.maxX - 32, y: center - 2.5, width: 5, height: 5)
        closeButton.frame = NSRect(x: bounds.maxX - 24, y: center - 9, width: 18, height: 18)
        edge.frame = NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height)
        bottom.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        selectButton.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    @objc private func selectTab() { onSelect?() }
    @objc private func closeTab() { onClose?() }
}

private final class TabCloseButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false

    init() {
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .secondaryLabelColor
        toolTip = "Close Tab"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}
