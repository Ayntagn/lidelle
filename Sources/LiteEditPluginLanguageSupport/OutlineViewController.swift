import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor
import LiteEditLSP

@MainActor
package final class OutlineViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    package enum Mode: Int, CaseIterable {
        case outline, references, hierarchy

        package var title: String {
            switch self {
            case .outline: return L10n.text("Outline")
            case .references: return L10n.text("References")
            case .hierarchy: return L10n.text("Hierarchy")
            }
        }
    }

    package final class Item: NSObject {
        package let title: String
        package let detail: String?
        package let icon: String?
        package let location: LSPLocation?
        package var children: [Item]
        package var loadChildren: (@MainActor () async throws -> [Item])?
        package var loadingTask: Task<Void, Never>?

        package init(_ title: String, detail: String? = nil, icon: String? = nil, location: LSPLocation? = nil,
             children: [Item] = [], loadChildren: (@MainActor () async throws -> [Item])? = nil) {
            self.title = title
            self.detail = detail
            self.icon = icon
            self.location = location
            self.children = loadChildren == nil ? children : [Item(L10n.text("Loading…"))]
            self.loadChildren = loadChildren
        }

        deinit { loadingTask?.cancel() }
    }

    private lazy var modes = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var hierarchyHeading = NSTextField(labelWithString: "")
    private lazy var header = NSStackView()
    private lazy var outline = LanguageOutlineView()
    private lazy var message = NSTextField(wrappingLabelWithString: "")
    private var hierarchyTitle = ""
    private var sections: [Mode: [Item]] = [:]
    private var messages: [Mode: String] = [
        .outline: L10n.text("Open a Go file to see its symbols."),
        .references: L10n.text("Use Find References to look up a Go symbol."),
        .hierarchy: L10n.text("Choose a call or type hierarchy from the Language menu."),
    ]

    package private(set) var mode: Mode = .outline
    package var onModeChange: ((Mode) -> Void)?
    package var onNavigate: ((LSPLocation) -> Void)?
    var canReview: () -> Bool = { false }
    var onReview: (([ReviewLocation], Int, NSView) -> Void)?

    package override func loadView() {
        view = NSView()
        modes.addItems(withTitles: Mode.allCases.map(\.title))
        for (item, symbol) in zip(modes.itemArray, ["list.bullet.indent", "arrow.up.right", "point.3.connected.trianglepath.dotted"]) {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        modes.selectItem(at: mode.rawValue)
        modes.controlSize = .small
        modes.target = self
        modes.action = #selector(selectLanguageSection)
        modes.setAccessibilityLabel(L10n.text("Language panel"))

        hierarchyHeading.font = Theme.uiFontSmall
        hierarchyHeading.textColor = Theme.statusText
        hierarchyHeading.lineBreakMode = .byTruncatingTail
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 7
        header.addArrangedSubview(modes)
        header.addArrangedSubview(hierarchyHeading)
        modes.widthAnchor.constraint(equalTo: header.widthAnchor).isActive = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Language item"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.rowHeight = 23
        outline.indentationPerLevel = 12
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(openClickedItem)
        outline.onReturn = { [weak self] in self?.openItem(at: self?.outline.selectedRow ?? -1) }
        outline.onReview = { [weak self] in self?.reviewItem(at: self?.outline.selectedRow ?? -1) }
        outline.contextMenu = { [weak self] row in self?.reviewMenu(at: row) }

        let scroll = NSScrollView()
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = outline

        message.font = Theme.uiFontSmall
        message.textColor = Theme.statusText
        message.maximumNumberOfLines = 0

        let separator = NSBox()
        separator.boxType = .separator
        for subview in [header, separator, scroll, message] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            message.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 12),
            message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
        ])
        refresh()
    }

    package func show(_ mode: Mode) {
        self.mode = mode
        if isViewLoaded { modes.selectItem(at: mode.rawValue) }
        if isViewLoaded { refresh() }
        onModeChange?(mode)
    }

    package func setItems(_ items: [Item], for mode: Mode, emptyMessage: String? = nil) {
        sections[mode] = items
        if let emptyMessage { messages[mode] = emptyMessage }
        if self.mode == mode && isViewLoaded { refresh() }
    }

    package func setHierarchy(_ items: [Item], title: String, emptyMessage: String) {
        hierarchyTitle = title
        setItems(items, for: .hierarchy, emptyMessage: emptyMessage)
    }

    package func invalidateHierarchy() {
        guard sections[.hierarchy]?.isEmpty == false else { return }
        setHierarchy([], title: "", emptyMessage: "Run the hierarchy command again after editing.")
    }

    private var items: [Item] { sections[mode] ?? [] }

    private func refresh() {
        outline.reloadData()
        if mode != .hierarchy {
            for item in items where !item.children.isEmpty { outline.expandItem(item) }
        } else if let root = items.first, items.count == 1 {
            outline.expandItem(root)
        }
        hierarchyHeading.stringValue = hierarchyTitle
        hierarchyHeading.isHidden = mode != .hierarchy || hierarchyTitle.isEmpty
        message.stringValue = messages[mode] ?? ""
        message.isHidden = !items.isEmpty
    }

    @objc private func selectLanguageSection() {
        guard let mode = Mode(rawValue: modes.indexOfSelectedItem) else { return }
        show(mode)
    }

    @objc private func openClickedItem() {
        guard !outline.isClickingDisclosure else { return }
        openItem(at: outline.clickedRow)
    }

    private func openItem(at row: Int) {
        guard row >= 0, let item = outline.item(atRow: row) as? Item, let location = item.location else { return }
        onNavigate?(location)
    }

    func reviewItem(at row: Int) {
        guard canReview(), mode != .outline, row >= 0, let item = outline.item(atRow: row) as? Item else { return }
        var locations: [ReviewLocation] = []
        var selected: Int?
        func collect(_ items: [Item]) {
            for candidate in items {
                if let location = candidate.location.flatMap({ ReviewLocation($0, subtitle: mode == .hierarchy ? candidate.title : nil) }) {
                    if candidate === item { selected = locations.count }
                    locations.append(location)
                }
                collect(candidate.children)
            }
        }
        collect(items)
        if let selected { onReview?(locations, selected, outline) }
    }

    private func reviewMenu(at row: Int) -> NSMenu? {
        guard canReview(), mode != .outline, row >= 0, (outline.item(atRow: row) as? Item)?.location != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(WorkspaceMenuItem(title: L10n.text("Peek in Review Window")) { [weak self] in
            self?.reviewItem(at: row)
        })
        return menu
    }

    package func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? items.count
    }

    package func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Item)?.children ?? items)[index]
    }

    package func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.children.isEmpty == false
    }

    package func outlineView(_ outlineView: NSOutlineView, shouldExpandItem object: Any) -> Bool {
        guard let item = object as? Item, let load = item.loadChildren else { return true }
        item.loadChildren = nil
        item.loadingTask = Task { [weak self, weak item] in
            let children: [Item]
            do {
                let results = try await load()
                children = results.isEmpty ? [Item(L10n.text("No related symbols"))] : results
            } catch is CancellationError {
                return
            } catch {
                children = [Item(error.localizedDescription, icon: "exclamationmark.circle")]
            }
            guard !Task.isCancelled, let self, let item else { return }
            item.children = children
            item.loadingTask = nil
            if self.mode == .hierarchy, self.outline.row(forItem: item) >= 0 {
                self.outline.reloadItem(item, reloadChildren: true)
            }
        }
        return true
    }

    package func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let title = NSTextField(labelWithString: item.title)
        title.font = Theme.uiFontSmall
        title.textColor = .labelColor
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
    var onReview: (() -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?
    private(set) var isClickingDisclosure = false

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        isClickingDisclosure = row >= 0 && frameOfOutlineCell(atRow: row).contains(point)
        defer { isClickingDisclosure = false }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r", event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .option {
            onReview?()
        } else if event.charactersIgnoringModifiers == "\r" {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil))) ?? super.menu(for: event)
    }
}
