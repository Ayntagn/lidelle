import LiteEditPluginAPI
import AppKit
import LiteEditEditor
import LiteEditCore

@MainActor
package protocol TabBarViewDelegate: AnyObject {
    func tabBarDidSelectTab(id: TabID)
    func tabBarDidCloseTab(id: TabID)
}

package enum TabID: Hashable {
    case document(DocumentID)
    case diff
}

package struct TabItem: Equatable {
    package let id: TabID
    package let title: String
    package let isModified: Bool
    package let icon: WorkspaceIconBadge

    package init(id: TabID, title: String, isModified: Bool, icon: WorkspaceIconBadge = .document) {
        self.id = id
        self.title = title
        self.isModified = isModified
        self.icon = icon
    }
}

package struct TabMenuAction {
    package let title: String
    package var enabled = true
    package let perform: () -> Void

    package init(title: String, enabled: Bool = true, perform: @escaping () -> Void) {
        self.title = title
        self.enabled = enabled
        self.perform = perform
    }
}

package final class TabBarView: AppearanceBackgroundView, NSDraggingSource {
    package weak var delegate: TabBarViewDelegate?
    package var onBack: (() -> Void)?
    package var onForward: (() -> Void)?
    package var onToggleSplit: (() -> Void)?
    package var onSelect: ((TabID) -> Void)?
    package var onClose: ((TabID) -> Void)?
    package var dragPayload: ((TabID) -> PaneTabDrag?)?
    package var onDrop: ((PaneTabDrag, Int, Bool, Bool) -> Bool)?
    package var menuActions: ((TabID) -> [TabMenuAction])?
    package let backButton = ChromeIconButton("chevron.left", label: L10n.text("Go Back"), size: 11)
    package let forwardButton = ChromeIconButton("chevron.right", label: L10n.text("Go Forward"), size: 11)
    package let splitButton = ChromeIconButton("rectangle.split.2x1", label: L10n.text("Toggle Editor Split"))
    private let overflowButton = ChromeIconButton("ellipsis", label: L10n.text("Editor Tabs"))
    private let navigationSeparator = AppearanceBackgroundView(fillColor: .separatorColor)
    private let splitSeparator = AppearanceBackgroundView(fillColor: .separatorColor)

    package private(set) var tabs: [TabItem] = []
    private var indices: [TabID: Int] = [:]
    private var items: [TabStripItemView] = []
    private var selectedID: TabID?
    private var pendingReveal = false
    private let scroll = NSScrollView()
    private let track = NSView()
    private let bottomBorder = AppearanceBackgroundView(fillColor: .separatorColor)
    private let insertionMarker = DropHighlightView()
    private var paneFocused = false
    private var splitActive = false
    private var palette: ThemePalette?
    private let minimumTabWidth: CGFloat = 94
    private let maximumTabWidth: CGFloat = 180

    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        fillColor = Theme.tabBarBg
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = track
        addSubview(scroll)
        for child in [bottomBorder, navigationSeparator, splitSeparator, backButton, forwardButton, splitButton, overflowButton] {
            addSubview(child)
        }
        backButton.target = self
        backButton.action = #selector(goBack)
        forwardButton.target = self
        forwardButton.action = #selector(goForward)
        splitButton.target = self
        splitButton.action = #selector(toggleSplit)
        overflowButton.target = self
        overflowButton.action = #selector(showOverflow)
        updateHistory(back: false, forward: false)
        updateSplit(label: nil, active: false)
        addSubview(insertionMarker)
        registerForDraggedTypes([PaneTabDrag.pasteboardType])
        setAccessibilityRole(.tabGroup)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package func updateHistory(back: Bool, forward: Bool) {
        backButton.isEnabled = back
        forwardButton.isEnabled = forward
    }

    package func updateSplit(label: String?, active: Bool) {
        splitActive = active
        splitButton.isEnabled = label != nil
        splitButton.toolTip = label ?? L10n.text("Editor split unavailable")
        splitButton.setAccessibilityLabel(splitButton.toolTip)
        splitButton.setAccessibilityValue(active ? 1 : 0)
        splitButton.contentTintColor = active ? palette?.accent ?? .controlAccentColor : .secondaryLabelColor
    }

    package func setPaneFocused(_ focused: Bool) {
        guard paneFocused != focused else { return }
        paneFocused = focused
        updateFocusBorder()
        setAccessibilityLabel(focused ? L10n.text("Focused Editor Tabs") : L10n.text("Editor Tabs"))
        needsLayout = true
    }

    package func applyPalette(_ palette: ThemePalette) {
        self.palette = palette
        fillColor = palette.tabBar
        updateFocusBorder()
        if splitActive { splitButton.contentTintColor = palette.accent }
        for item in items { item.applyPalette(palette) }
    }

    private func updateFocusBorder() {
        let accent = palette?.accent ?? .controlAccentColor
        bottomBorder.fillColor = paneFocused ? accent.withAlphaComponent(0.85) : .separatorColor
    }

    package func showSplitMenu(_ actions: [TabMenuAction]) {
        let menu = makeMenu(actions)
        menu.popUp(positioning: nil, at: .zero, in: splitButton.isHidden ? overflowButton : splitButton)
    }

    private func makeMenu(_ actions: [TabMenuAction]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            let item = NSMenuItem(title: action.title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = action.enabled
            item.representedObject = action
            menu.addItem(item)
        }
        return menu
    }

    @objc private func runMenuAction(_ item: NSMenuItem) { (item.representedObject as? TabMenuAction)?.perform() }

    @objc private func goBack() { onBack?() }
    @objc private func goForward() { onForward?() }
    @objc private func toggleSplit() { onToggleSplit?() }

    @objc private func showOverflow() {
        let actions = tabs.map { tab in
            TabMenuAction(title: tab.title) { [weak self] in
                self?.onSelect?(tab.id)
                self?.delegate?.tabBarDidSelectTab(id: tab.id)
            }
        } + [
            TabMenuAction(title: L10n.text("Go Back"), enabled: backButton.isEnabled) { [weak self] in self?.goBack() },
            TabMenuAction(title: L10n.text("Go Forward"), enabled: forwardButton.isEnabled) { [weak self] in self?.goForward() },
            TabMenuAction(title: splitButton.toolTip ?? L10n.text("Toggle Editor Split"),
                          enabled: splitButton.isEnabled) { [weak self] in self?.toggleSplit() },
        ]
        makeMenu(actions).popUp(positioning: nil, at: .zero, in: overflowButton)
    }

    package func tabView(for id: TabID) -> TabStripItemView? {
        indices[id].map { items[$0] }
    }

    package func setTabs(_ newTabs: [TabItem], selectedID: TabID?) {
        if self.selectedID != selectedID { pendingReveal = true }
        self.selectedID = selectedID
        if tabs.map(\.id) != newTabs.map(\.id) {
            items.forEach { $0.removeFromSuperview() }
            indices = Dictionary(uniqueKeysWithValues: newTabs.enumerated().map { ($0.element.id, $0.offset) })
            items = newTabs.map { tab in
                let view = TabStripItemView(item: tab)
                if let palette { view.applyPalette(palette) }
                view.onSelect = { [weak self] in
                    self?.onSelect?(tab.id)
                    self?.delegate?.tabBarDidSelectTab(id: tab.id)
                }
                view.onClose = { [weak self] in
                    self?.onClose?(tab.id)
                    self?.delegate?.tabBarDidCloseTab(id: tab.id)
                }
                view.selectButton.onDrag = { [weak self, weak view] event in
                    guard let self, let view else { return false }
                    return self.beginTabDrag(tab.id, view: view, event: event)
                }
                view.selectButton.contextMenu = { [weak self] in
                    guard let self, let actions = self.menuActions?(tab.id), !actions.isEmpty else { return nil }
                    return self.makeMenu(actions)
                }
                track.addSubview(view)
                return view
            }
            needsLayout = true
        } else {
            for (index, tab) in newTabs.enumerated() where tab != tabs[index] { items[index].update(tab) }
        }
        tabs = newTabs
        for (tab, view) in zip(tabs, items) { view.setSelected(tab.id == selectedID) }
        if !needsLayout { revealSelectedTab() }
    }

    package func selectTab(id: TabID?) {
        guard id != selectedID else { return }
        if let selectedID { tabView(for: selectedID)?.setSelected(false) }
        selectedID = id
        if let id { tabView(for: id)?.setSelected(true) }
        pendingReveal = true
        if !needsLayout { revealSelectedTab() }
    }

    package func updateTab(_ item: TabItem) {
        guard let index = indices[item.id], tabs[index] != item else { return }
        tabs[index] = item
        items[index].update(item)
    }

    package override func layout() {
        super.layout()
        let hairline = 1 / (window?.backingScaleFactor ?? 1)
        let compact = bounds.width < minimumTabWidth + 54 + 32
        let leading: CGFloat = compact ? 0 : 54
        let trailing = min(bounds.width, 32)
        let buttonY = min(1, bounds.height)
        let buttonHeight = max(0, bounds.height - 2)
        for child in [backButton, forwardButton, navigationSeparator, splitButton] { child.isHidden = compact }
        overflowButton.isHidden = !compact
        bottomBorder.frame = NSRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, paneFocused ? 2 * hairline : hairline))
        backButton.frame = compact ? .zero : NSRect(x: 3, y: buttonY, width: 24, height: buttonHeight)
        forwardButton.frame = compact ? .zero : NSRect(x: 27, y: buttonY, width: 24, height: buttonHeight)
        navigationSeparator.frame = compact ? .zero : NSRect(x: leading - hairline, y: 0, width: hairline, height: bounds.height)
        splitSeparator.frame = NSRect(x: bounds.width - trailing, y: 0, width: min(hairline, trailing), height: bounds.height)
        splitButton.frame = compact ? .zero : NSRect(x: bounds.width - trailing + 3, y: buttonY, width: 26, height: buttonHeight)
        overflowButton.frame = compact
            ? NSRect(x: bounds.width - trailing, y: buttonY, width: trailing, height: buttonHeight)
            : .zero
        scroll.frame = NSRect(x: leading, y: 0, width: max(0, bounds.width - leading - trailing), height: bounds.height)
        let width = min(maximumTabWidth, max(minimumTabWidth, floor(scroll.frame.width / CGFloat(max(1, items.count)))))
        track.frame = NSRect(x: 0, y: 0, width: CGFloat(items.count) * width, height: bounds.height)
        for (index, item) in items.enumerated() {
            item.frame = NSRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
        }
        revealSelectedTab()
    }

    private func beginTabDrag(_ id: TabID, view: NSView, event: NSEvent) -> Bool {
        guard let payload = dragPayload?(id), let data = try? JSONEncoder().encode(payload),
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setData(data, forType: PaneTabDrag.pasteboardType)
        let drag = NSDraggingItem(pasteboardWriter: pasteboardItem)
        drag.setDraggingFrame(convert(view.bounds, from: view), contents: image)
        let session = beginDraggingSession(with: [drag], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        return true
    }

    package func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : []
    }

    package override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    package override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let (index, x) = dropSlot(at: convert(sender.draggingLocation, from: nil))
        let copy = PaneTabDrag.wantsCopy(sender)
        guard let payload = PaneTabDrag.read(from: sender.draggingPasteboard),
              onDrop?(payload, index, copy, false) == true else {
            insertionMarker.isHidden = true
            return []
        }
        let markerWidth = min(3, scroll.frame.width)
        insertionMarker.frame = NSRect(x: x - markerWidth / 2, y: min(2, bounds.height),
                                       width: markerWidth, height: max(0, bounds.height - 4))
        insertionMarker.isHidden = insertionMarker.frame.isEmpty
        return copy ? .copy : .move
    }

    package override func draggingExited(_ sender: NSDraggingInfo?) { insertionMarker.isHidden = true }
    package override func draggingEnded(_ sender: NSDraggingInfo) { insertionMarker.isHidden = true }

    package override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        PaneTabDrag.read(from: sender.draggingPasteboard) != nil
    }

    package override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertionMarker.isHidden = true
        guard let payload = PaneTabDrag.read(from: sender.draggingPasteboard) else { return false }
        let (index, _) = dropSlot(at: convert(sender.draggingLocation, from: nil))
        return onDrop?(payload, index, PaneTabDrag.wantsCopy(sender), true) == true
    }

    private func dropSlot(at point: NSPoint) -> (Int, CGFloat) {
        let documentViews = zip(tabs, items).compactMap { $0.id == .diff ? nil : $1 }
        let localX = track.convert(point, from: self).x
        let index = documentViews.firstIndex { $0.frame.midX > localX } ?? documentViews.count
        let trackX = index < documentViews.count
            ? documentViews[index].frame.minX
            : documentViews.last?.frame.maxX ?? track.bounds.maxX
        let x = convert(NSPoint(x: trackX, y: 0), from: track).x
        let edge = min(1.5, scroll.frame.width / 2)
        return (index, min(max(x, scroll.frame.minX + edge), scroll.frame.maxX - edge))
    }

    private func revealSelectedTab() {
        guard pendingReveal, let selectedID, let item = tabView(for: selectedID),
              !item.frame.isEmpty, !scroll.frame.isEmpty else { return }
        pendingReveal = false
        track.scrollToVisible(item.frame)
    }
}

package final class TabStripItemView: AppearanceBackgroundView {
    package let selectButton = TabSelectionButton(title: "", target: nil, action: nil)
    package let closeButton = ChromeIconButton("xmark", label: L10n.text("Close Tab"), size: 9)
    package let modifiedIndicator = AppearanceBackgroundView(fillColor: .secondaryLabelColor)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let edge = AppearanceBackgroundView(fillColor: .separatorColor)
    package private(set) var isSelected = false
    private var isHovered = false
    private var tracking: NSTrackingArea?
    private var palette: ThemePalette?
    package var onSelect: (() -> Void)?
    package var onClose: (() -> Void)?

    package init(item: TabItem) {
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

        for child in [icon, label, modifiedIndicator, edge, selectButton, closeButton] { addSubview(child) }
        update(item)
        updateAppearance()
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package func update(_ item: TabItem) {
        label.stringValue = item.title
        let badge = item.id == .diff ? WorkspaceIconBadge(symbol: "arrow.left.arrow.right") : item.icon
        badge.apply(to: icon, size: 11)
        toolTip = item.title
        selectButton.setAccessibilityLabel(item.isModified ? L10n.format("%@, modified", item.title) : item.title)
        closeButton.setAccessibilityLabel(L10n.format("Close %@", item.title))
        modifiedIndicator.isHidden = !item.isModified
    }

    package func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        selectButton.setAccessibilityValue(selected ? 1 : 0)
        updateAppearance()
    }

    private func updateAppearance() {
        fillColor = isSelected ? palette?.tabActive ?? Theme.tabActiveBg : palette?.tabBar ?? Theme.tabBarBg
        label.textColor = isSelected ? .labelColor : .secondaryLabelColor
        label.font = .systemFont(ofSize: 12, weight: isSelected ? .medium : .regular)
        closeButton.isHidden = !(isSelected || isHovered)
    }

    package func applyPalette(_ palette: ThemePalette) {
        self.palette = palette
        updateAppearance()
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    package override func layout() {
        super.layout()
        selectButton.frame = bounds
        guard bounds.width >= 52, bounds.height >= 18 else {
            for child in [icon, label, modifiedIndicator, closeButton, edge] { child.frame = .zero }
            return
        }
        let center = bounds.midY
        icon.frame = NSRect(x: 9, y: center - 7, width: 14, height: 14)
        label.frame = NSRect(x: 28, y: center - 8, width: max(0, bounds.width - 62), height: 16)
        modifiedIndicator.frame = NSRect(x: bounds.maxX - 32, y: center - 2.5, width: 5, height: 5)
        closeButton.frame = NSRect(x: bounds.maxX - 24, y: center - 9, width: 18, height: 18)
        let hairline = 1 / (window?.backingScaleFactor ?? 1)
        edge.frame = NSRect(x: bounds.maxX - hairline, y: 0, width: hairline, height: bounds.height)
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    package override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    package override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    @objc private func selectTab() { onSelect?() }
    @objc private func closeTab() { onClose?() }
}

package final class TabSelectionButton: NSButton {
    package var onDrag: ((NSEvent) -> Bool)?
    package var contextMenu: (() -> NSMenu?)?

    package override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() ?? super.menu(for: event) }

    package override func mouseDown(with event: NSEvent) {
        guard let onDrag, let window else {
            super.mouseDown(with: event)
            return
        }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { performClick(nil) }
                return
            }
            let start = event.locationInWindow
            let end = next.locationInWindow
            if hypot(end.x - start.x, end.y - start.y) >= 4, onDrag(next) { return }
        }
    }
}
