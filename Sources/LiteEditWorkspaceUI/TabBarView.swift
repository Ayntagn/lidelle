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

    package var tabs: [TabItem] { track.tabs }
    private var pendingReveal = false
    private let scroll = NSScrollView()
    private let track = TabStripCanvasView()
    private let bottomBorder = AppearanceBackgroundView(fillColor: .separatorColor)
    private let insertionMarker = DropHighlightView()
    private var paneFocused = false
    private var splitActive = false
    private var palette: ThemePalette?
    private let minimumTabWidth: CGFloat = 94
    private let maximumTabWidth: CGFloat = 180

    package override init(frame: NSRect) {
        super.init(frame: frame)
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
        track.owner = self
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
        if backButton.isEnabled != back { backButton.isEnabled = back }
        if forwardButton.isEnabled != forward { forwardButton.isEnabled = forward }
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
        track.palette = palette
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
            TabMenuAction(title: tab.title) { [weak self] in self?.activateTab(tab.id) }
        } + [
            TabMenuAction(title: L10n.text("Go Back"), enabled: backButton.isEnabled) { [weak self] in self?.goBack() },
            TabMenuAction(title: L10n.text("Go Forward"), enabled: forwardButton.isEnabled) { [weak self] in self?.goForward() },
            TabMenuAction(title: splitButton.toolTip ?? L10n.text("Toggle Editor Split"),
                          enabled: splitButton.isEnabled) { [weak self] in self?.toggleSplit() },
        ]
        makeMenu(actions).popUp(positioning: nil, at: .zero, in: overflowButton)
    }

    package func tabFrame(for id: TabID) -> NSRect? { track.frame(for: id) }

    package func setTabs(_ newTabs: [TabItem], selectedID: TabID?) {
        if track.selectedID != selectedID { pendingReveal = true }
        if track.setTabs(newTabs, selectedID: selectedID) { needsLayout = true }
        if !needsLayout { revealSelectedTab() }
    }

    package func selectTab(id: TabID?) {
        guard id != track.selectedID else { return }
        track.selectTab(id)
        pendingReveal = true
        if !needsLayout { revealSelectedTab() }
    }

    package func updateTab(_ item: TabItem) { track.updateTab(item) }

    package func updateModification(for id: TabID, isModified: Bool) {
        track.updateModification(for: id, isModified: isModified)
    }

    fileprivate func activateTab(_ id: TabID) {
        onSelect?(id)
        delegate?.tabBarDidSelectTab(id: id)
    }

    fileprivate func closeTab(_ id: TabID) {
        onClose?(id)
        delegate?.tabBarDidCloseTab(id: id)
    }

    fileprivate func contextMenu(for id: TabID) -> NSMenu? {
        guard let actions = menuActions?(id), !actions.isEmpty else { return nil }
        return makeMenu(actions)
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
        let width = min(maximumTabWidth, max(minimumTabWidth, floor(scroll.frame.width / CGFloat(max(1, tabs.count)))))
        track.updateGeometry(tabWidth: width, height: bounds.height)
        revealSelectedTab()
    }

    fileprivate func beginTabDrag(_ id: TabID, event: NSEvent) -> Bool {
        guard let payload = dragPayload?(id), let data = try? JSONEncoder().encode(payload),
              let frame = track.frame(for: id), !frame.isEmpty,
              let rep = track.bitmapImageRepForCachingDisplay(in: frame) else { return false }
        track.cacheDisplay(in: frame, to: rep)
        let image = NSImage(size: frame.size)
        image.addRepresentation(rep)
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setData(data, forType: PaneTabDrag.pasteboardType)
        let drag = NSDraggingItem(pasteboardWriter: pasteboardItem)
        drag.setDraggingFrame(convert(frame, from: track), contents: image)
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
        let localX = track.convert(point, from: self).x
        let (index, trackX) = track.dropSlot(at: localX)
        let x = convert(NSPoint(x: trackX, y: 0), from: track).x
        let edge = min(1.5, scroll.frame.width / 2)
        return (index, min(max(x, scroll.frame.minX + edge), scroll.frame.maxX - edge))
    }

    private func revealSelectedTab() {
        guard pendingReveal, let selectedID = track.selectedID, let frame = track.frame(for: selectedID),
              !frame.isEmpty, !scroll.frame.isEmpty else { return }
        pendingReveal = false
        track.scrollToVisible(frame)
    }
}

private final class TabStripCanvasView: NSView, NSViewToolTipOwner {
    private struct Geometry {
        let frame: NSRect
        let close: NSRect
    }

    private struct Hit: Equatable {
        let id: TabID
        let close: Bool
    }

    private struct AccessibilityPair {
        let tab: ChromeAccessibilityElement
        let close: ChromeAccessibilityElement
    }

    weak var owner: TabBarView?
    private(set) var tabs: [TabItem] = []
    private(set) var selectedID: TabID?
    var palette: ThemePalette? { didSet { needsDisplay = true } }

    private static let tabFont = NSFont.systemFont(ofSize: 12)
    private static let selectedFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private var indices: [TabID: Int] = [:]
    private var geometry: [Geometry] = []
    private var tabWidth: CGFloat = 0
    private var tracking: NSTrackingArea?
    private var hover: Hit?
    private var pressed: (hit: Hit, start: NSPoint)?
    private var keyboardFocus: Hit?
    private var elements: [TabID: AccessibilityPair]?

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setTabs(_ newTabs: [TabItem], selectedID: TabID?) -> Bool {
        let orderChanged = tabs.count != newTabs.count || !zip(tabs, newTabs).allSatisfy { $0.id == $1.id }
        if orderChanged {
            indices = Dictionary(uniqueKeysWithValues: newTabs.enumerated().map { ($0.element.id, $0.offset) })
            if let keyboardFocus, indices[keyboardFocus.id] == nil { self.keyboardFocus = nil }
            if let hover, indices[hover.id] == nil { self.hover = nil }
        }
        let changed = orderChanged || newTabs != tabs
        if changed {
            tabs = newTabs
            needsDisplay = true
        }
        selectTab(selectedID)
        if changed { updateAccessibility(layoutChanged: orderChanged) }
        return orderChanged
    }

    func selectTab(_ id: TabID?) {
        guard selectedID != id else { return }
        let previous = selectedID
        selectedID = id
        invalidate(previous)
        invalidate(id)
        if let previous { elements?[previous]?.tab.setAccessibilityValue(0) }
        if let id { elements?[id]?.tab.setAccessibilityValue(1) }
        if elements != nil { NSAccessibility.post(element: self, notification: .selectedChildrenChanged) }
    }

    func updateTab(_ tab: TabItem) {
        guard let index = indices[tab.id], tabs[index] != tab else { return }
        tabs[index] = tab
        invalidate(tab.id)
        if let pair = elements?[tab.id] { updateLabels(for: tab, pair: pair) }
    }

    func updateModification(for id: TabID, isModified: Bool) {
        guard let index = indices[id], tabs[index].isModified != isModified else { return }
        let current = tabs[index]
        updateTab(TabItem(id: id, title: current.title, isModified: isModified, icon: current.icon))
    }

    func updateGeometry(tabWidth: CGFloat, height: CGFloat) {
        guard self.tabWidth != tabWidth || bounds.height != height || geometry.count != tabs.count else { return }
        self.tabWidth = tabWidth
        frame = NSRect(x: 0, y: 0, width: tabWidth * CGFloat(tabs.count), height: height)
        geometry = tabs.indices.map { index in
            let frame = NSRect(x: CGFloat(index) * tabWidth, y: 0, width: tabWidth, height: height)
            let close = height >= 18
                ? NSRect(x: frame.maxX - 24, y: frame.midY - 9, width: 18, height: 18)
                : .zero
            return Geometry(frame: frame, close: close)
        }
        removeAllToolTips()
        for tab in geometry where !tab.frame.isEmpty { addToolTip(tab.frame, owner: self, userData: nil) }
        updateAccessibility(layoutChanged: true)
        needsDisplay = true
    }

    func frame(for id: TabID) -> NSRect? {
        guard let index = indices[id], geometry.indices.contains(index) else { return nil }
        return geometry[index].frame
    }

    func dropSlot(at x: CGFloat) -> (Int, CGFloat) {
        var count = 0
        var end = bounds.maxX
        for (tab, rects) in zip(tabs, geometry) where tab.id != .diff {
            if rects.frame.midX > x { return (count, rects.frame.minX) }
            count += 1
            end = rects.frame.maxX
        }
        return (count, end)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard tabWidth > 0, !geometry.isEmpty else { return }
        let first = max(0, Int(floor(dirtyRect.minX / tabWidth)))
        let end = min(geometry.count, tabs.count, Int(ceil(dirtyRect.maxX / tabWidth)))
        guard first < end else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hairline = 1 / (window?.backingScaleFactor ?? 1)
            for index in first..<end { drawTab(tabs[index], geometry[index], hairline: hairline) }
        }
    }

    private func drawTab(_ tab: TabItem, _ rects: Geometry, hairline: CGFloat) {
        let rect = rects.frame
        let selected = selectedID == tab.id
        let background = selected ? palette?.tabActive ?? Theme.tabActiveBg : palette?.tabBar ?? Theme.tabBarBg
        background.setFill()
        rect.fill(using: .sourceOver)
        guard rect.height >= 18 else { return }

        let badge = tab.id == .diff ? WorkspaceIconBadge(symbol: "arrow.left.arrow.right") : tab.icon
        ChromeDrawing.drawIcon(badge, size: 11, in: NSRect(x: rect.minX + 9, y: rect.midY - 7, width: 14, height: 14))
        let label = NSRect(x: rect.minX + 30, y: rect.midY - 8, width: rect.width - 66, height: 16)
        ChromeDrawing.drawText(tab.title, font: selected ? Self.selectedFont : Self.tabFont,
                               color: selected ? .labelColor : .secondaryLabelColor, in: label)
        if tab.isModified {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - 32, y: rect.midY - 2.5, width: 5, height: 5)).fill()
        }

        if closeIsVisible(for: tab.id) {
            let close = Hit(id: tab.id, close: true)
            if (hover == close || pressed?.hit == close), window?.isKeyWindow == true {
                ChromeDrawing.drawHighlight(in: rects.close.insetBy(dx: 2, dy: 2), pressed: pressed?.hit == close)
            }
            ChromeDrawing.drawIcon(WorkspaceIconBadge(symbol: "xmark"), size: 9, in: rects.close.insetBy(dx: 5, dy: 5))
        }
        NSColor.separatorColor.setFill()
        NSRect(x: rect.maxX - hairline, y: rect.minY, width: hairline, height: rect.height).fill()

        if window?.firstResponder === self, let focus = focusedHit, focus.id == tab.id {
            ChromeDrawing.drawFocus(in: focus.close ? rects.close : rect)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func closeIsVisible(for id: TabID) -> Bool {
        selectedID == id || hover?.id == id || (window?.firstResponder === self && focusedHit?.id == id)
    }

    private func hit(at point: NSPoint, revealsClose: Bool = false) -> Hit? {
        guard tabWidth > 0, bounds.contains(point) else { return nil }
        let index = Int(floor(point.x / tabWidth))
        guard tabs.indices.contains(index), geometry.indices.contains(index) else { return nil }
        let id = tabs[index].id
        let close = (revealsClose || closeIsVisible(for: id)) && geometry[index].close.contains(point)
        return Hit(id: id, close: close)
    }

    private func invalidate(_ id: TabID?) {
        if let id, let rect = frame(for: id) { setNeedsDisplay(rect) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func updateHover(_ new: Hit?) {
        guard hover != new else { return }
        invalidate(hover?.id)
        hover = new
        invalidate(new?.id)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateHover(visibleRect.contains(point) ? hit(at: point, revealsClose: true) : nil)
    }

    override func mouseExited(with event: NSEvent) { updateHover(nil) }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let hit = hit(at: point) {
            pressed = (hit, event.locationInWindow)
            invalidate(hit.id)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed, !pressed.hit.close else { return }
        let point = event.locationInWindow
        if hypot(point.x - pressed.start.x, point.y - pressed.start.y) >= 4,
           owner?.beginTabDrag(pressed.hit.id, event: event) == true {
            self.pressed = nil
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressed else { return }
        self.pressed = nil
        invalidate(pressed.hit.id)
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point), hit(at: point) == pressed.hit else { return }
        perform(pressed.hit)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let tab = hit(at: convert(event.locationInWindow, from: nil)) {
            owner?.closeTab(tab.id)
        } else {
            super.otherMouseUp(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tab = hit(at: convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        return owner?.contextMenu(for: tab.id)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        guard let hit = hit(at: point), let index = indices[hit.id] else { return "" }
        return hit.close ? L10n.text("Close Tab") : tabs[index].title
    }

    private var focusedHit: Hit? {
        keyboardFocus ?? (selectedID ?? tabs.first?.id).map { Hit(id: $0, close: false) }
    }

    override var acceptsFirstResponder: Bool { !tabs.isEmpty }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { keyboardFocus = nil; needsDisplay = true; return true }

    override func keyDown(with event: NSEvent) {
        guard let focus = focusedHit, let index = indices[focus.id],
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.specialKey {
        case .leftArrow, .rightArrow:
            let next = index + (event.specialKey == .leftArrow ? -1 : 1)
            if tabs.indices.contains(next) { setFocus(Hit(id: tabs[next].id, close: false)) }
        case .downArrow: setFocus(Hit(id: focus.id, close: true))
        case .upArrow: setFocus(Hit(id: focus.id, close: false))
        case .enter, .carriageReturn, .newline: perform(focus)
        case .backspace, .delete, .deleteForward: perform(Hit(id: focus.id, close: true))
        case nil where event.charactersIgnoringModifiers == " ": perform(focus)
        default: super.keyDown(with: event)
        }
    }

    private func setFocus(_ hit: Hit) {
        invalidate(focusedHit?.id)
        keyboardFocus = hit
        invalidate(hit.id)
        if let frame = frame(for: hit.id) { scrollToVisible(frame) }
        if let pair = elements?[hit.id] {
            NSAccessibility.post(element: hit.close ? pair.close : pair.tab, notification: .focusedUIElementChanged)
        }
    }

    private func perform(_ hit: Hit) {
        guard indices[hit.id] != nil else { return }
        if hit.close { owner?.closeTab(hit.id) }
        else { owner?.activateTab(hit.id) }
    }

    override func accessibilityChildren() -> [Any]? {
        if elements == nil {
            elements = [:]
            updateAccessibility()
        }
        return tabs.flatMap { tab -> [ChromeAccessibilityElement] in
            guard let pair = elements?[tab.id] else { return [] }
            return [pair.tab, pair.close]
        }
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window, let hit = hit(at: convert(window.convertPoint(fromScreen: point), from: nil)) else {
            return super.accessibilityHitTest(point)
        }
        if elements == nil { _ = accessibilityChildren() }
        guard let pair = elements?[hit.id] else { return self }
        return hit.close ? pair.close : pair.tab
    }

    private func updateAccessibility(layoutChanged: Bool = false) {
        guard var pairs = elements else { return }
        pairs = pairs.filter { indices[$0.key] != nil }
        for (index, tab) in tabs.enumerated() {
            let pair = pairs[tab.id] ?? AccessibilityPair(tab: makeElement(id: tab.id, close: false),
                                                         close: makeElement(id: tab.id, close: true))
            updateLabels(for: tab, pair: pair)
            pair.tab.setAccessibilityValue(tab.id == selectedID ? 1 : 0)
            if geometry.indices.contains(index) {
                pair.tab.frameInHost = geometry[index].frame
                pair.close.frameInHost = geometry[index].close
            }
            pairs[tab.id] = pair
        }
        elements = pairs
        if layoutChanged { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    private func updateLabels(for tab: TabItem, pair: AccessibilityPair) {
        pair.tab.setAccessibilityLabel(tab.isModified ? L10n.format("%@, modified", tab.title) : tab.title)
        pair.close.setAccessibilityLabel(L10n.format("Close %@", tab.title))
    }

    private func makeElement(id: TabID, close: Bool) -> ChromeAccessibilityElement {
        let element = ChromeAccessibilityElement(role: close ? .button : .radioButton, host: self)
        let hit = Hit(id: id, close: close)
        element.press = { [weak self] in
            guard let self, self.indices[id] != nil else { return false }
            self.perform(hit)
            return true
        }
        if !close {
            element.showMenu = { [weak self] in
                guard let self, let rect = self.frame(for: id),
                      let menu = self.owner?.contextMenu(for: id) else { return false }
                self.scrollToVisible(rect)
                menu.popUp(positioning: nil, at: rect.origin, in: self)
                return true
            }
        }
        element.hasFocus = { [weak self] in
            guard let self else { return false }
            return self.window?.firstResponder === self && self.focusedHit == hit
        }
        element.takeFocus = { [weak self] in
            guard let self, self.indices[id] != nil else { return }
            self.window?.makeFirstResponder(self)
            self.setFocus(hit)
        }
        return element
    }
}
