import AppKit
import LiteEditEditor
import LiteEditLSP

@MainActor
final class OutlineViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Mode: Int, CaseIterable {
        case outline, references, diagnostics

        var title: String {
            switch self {
            case .outline: return "Outline"
            case .references: return "References"
            case .diagnostics: return "Diagnostics"
            }
        }
    }

    final class Item: NSObject {
        let title: String
        let detail: String?
        let icon: String?
        let location: LSPLocation?
        let children: [Item]

        init(_ title: String, detail: String? = nil, icon: String? = nil, location: LSPLocation? = nil,
             children: [Item] = []) {
            self.title = title
            self.detail = detail
            self.icon = icon
            self.location = location
            self.children = children
        }
    }

    private let modes = NSSegmentedControl(labels: Mode.allCases.map(\.title), trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let outline = LanguageOutlineView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var sections: [Mode: [Item]] = [:]
    private var messages: [Mode: String] = [
        .outline: "Open a Go file to see its symbols.",
        .references: "Use Find References to look up a Go symbol.",
        .diagnostics: "No workspace diagnostics.",
    ]

    private(set) var mode: Mode = .outline
    var onModeChange: ((Mode) -> Void)?
    var onNavigate: ((LSPLocation) -> Void)?

    override func loadView() {
        view = NSView()
        modes.selectedSegment = mode.rawValue
        modes.controlSize = .mini
        modes.segmentStyle = .rounded
        modes.target = self
        modes.action = #selector(selectLanguageSection)
        modes.setAccessibilityLabel("Language panel")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Language item"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.rowHeight = 23
        outline.indentationPerLevel = 12
        outline.backgroundColor = Theme.sidebarBg
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(openClickedItem)
        outline.onReturn = { [weak self] in self?.openItem(at: self?.outline.selectedRow ?? -1) }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = outline

        message.font = Theme.uiFontSmall
        message.textColor = Theme.statusText
        message.maximumNumberOfLines = 0

        for subview in [modes, scroll, message] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            modes.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            modes.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            modes.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 4),
            modes.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: modes.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            message.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 12),
            message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
        ])
        refresh()
    }

    func show(_ mode: Mode) {
        self.mode = mode
        modes.selectedSegment = mode.rawValue
        if isViewLoaded { refresh() }
        onModeChange?(mode)
    }

    func setItems(_ items: [Item], for mode: Mode, emptyMessage: String? = nil) {
        sections[mode] = items
        if let emptyMessage { messages[mode] = emptyMessage }
        if self.mode == mode && isViewLoaded { refresh() }
    }

    private var items: [Item] { sections[mode] ?? [] }

    private func refresh() {
        outline.reloadData()
        for item in items where !item.children.isEmpty { outline.expandItem(item) }
        message.stringValue = messages[mode] ?? ""
        message.isHidden = !items.isEmpty
    }

    @objc private func selectLanguageSection() {
        guard let mode = Mode(rawValue: modes.selectedSegment) else { return }
        show(mode)
    }

    @objc private func openClickedItem() {
        openItem(at: outline.clickedRow)
    }

    private func openItem(at row: Int) {
        guard row >= 0, let item = outline.item(atRow: row) as? Item, let location = item.location else { return }
        onNavigate?(location)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? items.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Item)?.children ?? items)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let title = NSTextField(labelWithString: item.title)
        title.font = Theme.uiFontSmall
        title.textColor = Theme.foreground
        title.lineBreakMode = .byTruncatingTail
        let content = NSStackView()
        content.orientation = .horizontal
        content.spacing = 5
        content.alignment = .centerY
        if let icon = item.icon {
            let image = NSImageView()
            image.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            image.contentTintColor = Theme.statusText
            image.widthAnchor.constraint(equalToConstant: 13).isActive = true
            content.addArrangedSubview(image)
        }
        content.addArrangedSubview(title)
        if let detail = item.detail {
            let subtitle = NSTextField(labelWithString: detail)
            subtitle.font = Theme.uiFontSmall
            subtitle.textColor = Theme.statusText
            subtitle.lineBreakMode = .byTruncatingTail
            subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            content.addArrangedSubview(subtitle)
        }
        content.toolTip = [item.title, item.detail].compactMap { $0 }.joined(separator: "\n")
        return content
    }
}

private final class LanguageOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r" {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }
}
