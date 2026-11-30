import AppKit
import LiteEditEditor
import LiteEditCore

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
}

final class TabBarView: NSView {
    weak var delegate: TabBarViewDelegate?

    private(set) var tabs: [TabItem] = []
    private var indices: [TabID: Int] = [:]
    private var selectedID: TabID?

    private let tabHeight: CGFloat = 32
    private let tabWidth: CGFloat = 180

    private var bgLayers: [NSView] = []
    private var accentLayers: [NSView] = []
    private var titleLabels: [NSTextField] = []
    private var closeLabels: [NSTextField] = []
    private var separators: [NSView] = []
    private let bottomBorder = NSView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.tabBarBg.cgColor

        bottomBorder.wantsLayer = true
        bottomBorder.layer?.backgroundColor = Theme.border.cgColor
        addSubview(bottomBorder)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Public update API

    func setTabs(_ newTabs: [TabItem], selectedID: TabID?) {
        let needsRebuild = newTabs.count != tabs.count
        tabs = newTabs
        indices = Dictionary(uniqueKeysWithValues: tabs.enumerated().map { ($0.element.id, $0.offset) })
        self.selectedID = selectedID
        if needsRebuild {
            rebuildTabs()
        } else {
            updateLabels()
            for index in tabs.indices { updateAppearance(at: index) }
        }
    }

    func selectTab(id: TabID?) {
        guard id != selectedID else { return }
        let previous = selectedID
        selectedID = id
        if let previous, let index = indices[previous] { updateAppearance(at: index) }
        if let id, let index = indices[id] { updateAppearance(at: index) }
    }

    func updateTab(_ item: TabItem) {
        guard let index = indices[item.id], tabs[index] != item else { return }
        tabs[index] = item
        titleLabels[index].stringValue = item.isModified ? "● \(item.title)" : item.title
    }

    override func layout() {
        super.layout()
        let b = bounds
        bottomBorder.frame = NSRect(x: 0, y: tabHeight - 1, width: b.width, height: 1)

        let width = currentTabWidth
        for (i, bg) in bgLayers.enumerated() {
            let x = CGFloat(i) * width
            bg.frame = NSRect(x: x, y: 0, width: width, height: tabHeight)
            accentLayers[i].frame = NSRect(x: x, y: 0, width: width, height: 2)
            titleLabels[i].frame = NSRect(x: x + 9, y: 8, width: max(0, width - 36), height: 16)
            closeLabels[i].frame = NSRect(x: x + width - 22, y: 8, width: 14, height: 16)
            separators[i].frame = NSRect(x: x + width - 1, y: 4, width: 1, height: tabHeight - 8)
        }
    }

    private func clearAll() {
        for arr: [NSView] in [bgLayers, accentLayers, titleLabels, closeLabels, separators] {
            arr.forEach { $0.removeFromSuperview() }
        }
        bgLayers.removeAll(); accentLayers.removeAll()
        titleLabels.removeAll(); closeLabels.removeAll(); separators.removeAll()
    }

    private func rebuildTabs() {
        clearAll()

        for (_, tab) in tabs.enumerated() {
            let bg = NSView()
            bg.wantsLayer = true
            addSubview(bg)
            bgLayers.append(bg)

            let accent = NSView()
            accent.wantsLayer = true
            accent.layer?.backgroundColor = Theme.accent.cgColor
            addSubview(accent)
            accentLayers.append(accent)

            let sep = NSView()
            sep.wantsLayer = true
            sep.layer?.backgroundColor = Theme.tabBarBg.cgColor
            addSubview(sep)
            separators.append(sep)

            let displayTitle = tab.isModified ? "● \(tab.title)" : tab.title
            let lbl = NSTextField(labelWithString: displayTitle)
            lbl.font = NSFont.systemFont(ofSize: 12)
            lbl.lineBreakMode = .byTruncatingTail
            lbl.isBordered = false
            lbl.isEditable = false
            lbl.drawsBackground = false
            addSubview(lbl)
            titleLabels.append(lbl)

            let close = NSTextField(labelWithString: "×")
            close.font = NSFont.systemFont(ofSize: 14, weight: .light)
            close.alignment = .center
            close.isBordered = false
            close.isEditable = false
            close.drawsBackground = false
            addSubview(close)
            closeLabels.append(close)
        }

        addSubview(bottomBorder)
        needsLayout = true
        for index in tabs.indices { updateAppearance(at: index) }
    }

    private func updateLabels() {
        for (i, tab) in tabs.enumerated() where i < titleLabels.count {
            let displayTitle = tab.isModified ? "● \(tab.title)" : tab.title
            titleLabels[i].stringValue = displayTitle
        }
    }

    private func updateAppearance(at i: Int) {
        let active = tabs[i].id == selectedID
        bgLayers[i].layer?.backgroundColor = (active ? Theme.background : Theme.tabInactive).cgColor
        accentLayers[i].isHidden = !active
        titleLabels[i].textColor = active ? Theme.tabTextActive : Theme.tabText
        titleLabels[i].font = NSFont.systemFont(ofSize: 12, weight: active ? .medium : .regular)
        closeLabels[i].textColor = active ? Theme.tabText : Theme.tabText.withAlphaComponent(0.3)
        separators[i].isHidden = active
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let width = currentTabWidth
        let idx = Int(pt.x / width)
        guard idx >= 0, idx < tabs.count else { return }

        let tabRight = CGFloat(idx + 1) * width
        if pt.x > tabRight - 26 {
            delegate?.tabBarDidCloseTab(id: tabs[idx].id)
        } else {
            delegate?.tabBarDidSelectTab(id: tabs[idx].id)
        }
    }

    private var currentTabWidth: CGFloat {
        min(tabWidth, max(64, (bounds.width / CGFloat(max(1, tabs.count))).rounded(.down)))
    }
}
