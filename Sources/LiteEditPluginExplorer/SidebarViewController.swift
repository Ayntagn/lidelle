import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
package protocol SidebarDelegate: AnyObject {
    func sidebarDidSelectFile(_ url: URL, inNewTab: Bool)
}

@MainActor
package final class FileItem: NSObject {
    package let url: URL
    package let isDirectory: Bool
    private let isSymbolicLink: Bool
    package private(set) var children: [FileItem]?
    private let workspace: WorkspaceService

    package var name: String { url.lastPathComponent }

    package init(entry: WorkspaceEntry, workspace: WorkspaceService) {
        url = entry.url
        isDirectory = entry.isDirectory
        isSymbolicLink = entry.isSymbolicLink
        self.workspace = workspace
    }

    fileprivate convenience init(node: ExplorerFilterNode, workspace: WorkspaceService) {
        self.init(entry: node.entry, workspace: workspace)
        children = node.children.map { FileItem(node: $0, workspace: workspace) }
    }

    package func loadChildrenIfNeeded() {
        guard canExpand, children == nil else { return }
        children = workspace.children(of: url).map { FileItem(entry: $0, workspace: workspace) }
    }

    package var canExpand: Bool { isDirectory && !isSymbolicLink }

    package func refreshLoadedChildren(in directories: Set<String>, all: Bool) {
        guard let children, canExpand else { return }
        if all || directories.contains(url.path) {
            self.children = Self.merge(workspace.children(of: url), into: children, workspace: workspace)
        }
        for child in self.children ?? [] { child.refreshLoadedChildren(in: directories, all: all) }
    }

    package static func merge(_ entries: [WorkspaceEntry], into previous: [FileItem], workspace: WorkspaceService) -> [FileItem] {
        let byURL = Dictionary(uniqueKeysWithValues: previous.map { ($0.url, $0) })
        return entries.map { entry in
            if let item = byURL[entry.url], item.isDirectory == entry.isDirectory, item.isSymbolicLink == entry.isSymbolicLink {
                return item
            }
            return FileItem(entry: entry, workspace: workspace)
        }
    }
}

private struct ExplorerFilterNode: Sendable {
    let entry: WorkspaceEntry
    let children: [Self]

    static func matching(_ query: String, in root: URL, directory: URL) throws -> [Self] {
        try WorkspaceService.children(of: directory, in: root).compactMap { entry in
            try Task.checkCancellation()
            let children = entry.isDirectory && !entry.isSymbolicLink
                ? try matching(query, in: root, directory: entry.url) : []
            guard entry.relative.localizedCaseInsensitiveContains(query) || !children.isEmpty else { return nil }
            return Self(entry: entry, children: children)
        }
    }
}

// MARK: - Custom outline view that intercepts Cmd+Click

private final class SidebarOutlineView: NSOutlineView {
    var onCmdClick: ((_ row: Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let pt = convert(event.locationInWindow, from: nil)
            let row = self.row(at: pt)
            if row >= 0 {
                onCmdClick?(row)
                return
            }
        }
        super.mouseDown(with: event)
    }
}

private final class ExplorerRowView: NSTableRowView {
    override var isSelected: Bool {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    override var isEmphasized: Bool {
        didSet { if isEmphasized != oldValue { needsDisplay = true } }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isSelected = false
        isEmphasized = false
        needsDisplay = true
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard isSelected else { return }
        let redraw = bounds.intersection(visibleRect).intersection(dirtyRect)
        guard !redraw.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        redraw.clip()
        NSColor.controlAccentColor.withAlphaComponent(isEmphasized ? 0.18 : 0.12).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

// MARK: - Sidebar

package final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("ExplorerRowView")
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("ExplorerFileCell")

    package weak var sidebarDelegate: SidebarDelegate?
    package var onOperation: ((ExplorerCommand, FileItem?) -> Void)?
    package var onNewUntitled: (() -> Void)?

    package private(set) var outlineView: NSOutlineView!
    private var headerLabel: NSTextField!
    private var rootItems: [FileItem] = []
    private var fullTree: [FileItem] = []
    private var filtered = false
    private var fullTreeExpansions: Set<URL> = []
    private var filterQuery = ""
    private var filterTask: Task<Void, Never>?
    private let filter = NSSearchField()
    private let workspace: WorkspaceService

    package init(workspace: WorkspaceService) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }
    private var suppressSelectionCallback = false

    package override func loadView() {
        let wrapper = NSView()

        headerLabel = NSTextField(labelWithString: L10n.text("Files"))
        headerLabel.font = Theme.uiTitleFont
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.lineBreakMode = .byTruncatingMiddle
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(headerLabel)

        let sv = NSScrollView()
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.clipsToBounds = true
        sv.contentView.clipsToBounds = true
        sv.automaticallyAdjustsContentInsets = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        sv.drawsBackground = false
        sv.scrollerStyle = .overlay

        let outline = SidebarOutlineView()
        outlineView = outline
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.selectionHighlightStyle = .none
        outlineView.backgroundColor = .clear
        outlineView.indentationPerLevel = 16
        outlineView.rowHeight = 22
        outlineView.allowsMultipleSelection = false

        outline.onCmdClick = { [weak self] row in
            self?.handleNewTab(row: row)
        }

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("F"))
        col.isEditable = false
        outlineView.addTableColumn(col)
        outlineView.outlineTableColumn = col

        outlineView.dataSource = self
        outlineView.delegate = self

        let contextMenu = NSMenu()
        contextMenu.delegate = self
        outlineView.menu = contextMenu

        sv.documentView = outlineView
        wrapper.addSubview(sv)

        let add = ChromeIconButton("plus", label: L10n.text("New File"))
        add.target = self
        add.action = #selector(newFile)
        filter.controlSize = .small
        filter.font = Theme.uiFontSmall
        filter.placeholderString = L10n.text("Filter")
        filter.setAccessibilityLabel(L10n.text("Filter files"))
        filter.delegate = self
        filter.target = self
        filter.action = #selector(filterChanged)
        (filter.cell as? NSSearchFieldCell)?.searchButtonCell?.image =
            NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil)
        let footer = NSStackView(views: [add, filter])
        footer.alignment = .centerY
        footer.spacing = 4
        let separator = NSBox()
        separator.boxType = .separator
        for child in [footer, separator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(child)
        }

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 12),
            headerLabel.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 14),
            headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor, constant: -14),

            sv.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 8),
            sv.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 5),
            footer.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -7),
            footer.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 28),
            add.widthAnchor.constraint(equalToConstant: 25),
        ])

        view = wrapper
    }

    package func openFolder(_ url: URL) {
        filterTask?.cancel()
        filter.stringValue = ""
        filterQuery = ""
        filtered = false
        fullTreeExpansions = []
        fullTree = workspace.children(of: url).map { FileItem(entry: $0, workspace: workspace) }
        headerLabel.stringValue = url.lastPathComponent
        headerLabel.toolTip = url.lastPathComponent
        showTree(fullTree)
    }

    package var selectedItem: FileItem? { item(at: outlineView.selectedRow) }

    private func item(at row: Int) -> FileItem? {
        guard row >= 0 else { return nil }
        return outlineView.item(atRow: row) as? FileItem
    }

    @objc private func newFile() {
        if workspace.rootURL != nil { onOperation?(.newFile, selectedItem) }
        else { onNewUntitled?() }
    }

    package func refresh(_ changes: WorkspacePathChanges) {
        guard changes.requiresRescan || !changes.entries.isEmpty else { return }
        if !filtered { fullTreeExpansions = expandedItems() }
        let directories = Set(changes.directories.map(\.path))
        if changes.requiresRescan || directories.contains(changes.root.path) {
            fullTree = FileItem.merge(workspace.children(of: changes.root), into: fullTree, workspace: workspace)
        }
        for item in fullTree { item.refreshLoadedChildren(in: directories, all: changes.requiresRescan) }
        if filterQuery.isEmpty { showTree(fullTree) }
        else { setFilter(filterQuery, force: true) }
    }

    private func expandedItems() -> Set<URL> {
        Set((0..<outlineView.numberOfRows).compactMap { row in
            guard let item = outlineView.item(atRow: row) as? FileItem, outlineView.isItemExpanded(item) else { return nil }
            return item.url
        })
    }

    package func controlTextDidChange(_ notification: Notification) {
        filterChanged()
    }

    @objc private func filterChanged() {
        setFilter(filter.stringValue)
    }

    @discardableResult
    package func setFilter(_ query: String, force: Bool = false) -> Task<Void, Never>? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard force || query != filterQuery else { return filterTask }
        filterQuery = query
        filterTask?.cancel()
        filterTask = nil
        guard !query.isEmpty, let root = workspace.rootURL else {
            if filtered {
                filtered = false
                showTree(fullTree)
            }
            return nil
        }
        let task = Task { [weak self] in
            let scan = Task.detached(priority: .utility) { try ExplorerFilterNode.matching(query, in: root, directory: root) }
            let nodes = await withTaskCancellationHandler {
                try? await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard let self, let nodes, !Task.isCancelled else { return }
            if !self.filtered {
                self.fullTreeExpansions = self.expandedItems()
            }
            self.filtered = true
            self.showTree(nodes.map { FileItem(node: $0, workspace: self.workspace) })
        }
        filterTask = task
        return task
    }

    private func showTree(_ items: [FileItem]) {
        let selectedRow = outlineView.selectedRow
        let selected = selectedRow >= 0 ? (outlineView.item(atRow: selectedRow) as? FileItem)?.url : nil
        suppressSelectionCallback = true
        rootItems = items
        outlineView.reloadData()
        func expand(_ items: [FileItem]) {
            for item in items where item.isDirectory && (filtered || fullTreeExpansions.contains(item.url)) {
                outlineView.expandItem(item)
                expand(item.children ?? [])
            }
        }
        expand(items)
        if let selected { revealFile(selected) }
        suppressSelectionCallback = false
    }

    /// Expand parent directories and select the row matching `url`.
    package func revealFile(_ url: URL) {
        guard let relative = workspace.relativePath(for: url) else { return }
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return }

        let wasSuppressed = suppressSelectionCallback
        suppressSelectionCallback = true
        defer { suppressSelectionCallback = wasSuppressed }
        var currentItems = rootItems

        for (i, name) in components.enumerated() {
            guard let match = currentItems.first(where: { $0.name == name }) else { return }

            if i < components.count - 1 {
                guard match.isDirectory else { return }
                match.loadChildrenIfNeeded()
                outlineView.expandItem(match)
                currentItems = match.children ?? []
            } else {
                let row = outlineView.row(forItem: match)
                guard row >= 0 else { return }
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outlineView.scrollRowToVisible(row)
            }
        }
    }

    // MARK: - New tab handling

    private func handleNewTab(row: Int) {
        guard let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: true)
    }

    @objc private func contextOpenInNewTab(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0 else { return }
        handleNewTab(row: row)
    }

    // MARK: - Data source

    package func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return rootItems.count }
        guard let fi = item as? FileItem else { return 0 }
        fi.loadChildrenIfNeeded()
        return fi.children?.count ?? 0
    }

    package func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return rootItems[index] }
        return (item as! FileItem).children![index]
    }

    package func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let file = item as? FileItem, file.canExpand else { return false }
        return !filtered || file.children?.isEmpty == false
    }

    // MARK: - Delegate

    package func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let identifier = Self.rowIdentifier
        if let row = outlineView.makeView(withIdentifier: identifier, owner: self) as? ExplorerRowView { return row }
        let row = ExplorerRowView()
        row.identifier = identifier
        return row
    }

    package func outlineView(_ ov: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let fi = item as? FileItem else { return nil }
        let cell = ov.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? NSTableCellView ?? makeFileCell()
        cell.textField?.stringValue = fi.name
        if let icon = cell.imageView {
            let badge = fi.isDirectory ? WorkspaceIconBadge.folder : workspaceFileIcon(fi.url)
            badge.apply(to: icon)
        }
        return cell
    }

    private func makeFileCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellIdentifier
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.imageScaling = .scaleProportionallyDown

        let tf = NSTextField(labelWithString: "")
        tf.font = Theme.uiFont
        tf.textColor = Theme.sidebarText
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iv)
        cell.addSubview(tf)
        cell.imageView = iv
        cell.textField = tf

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16),
            iv.heightAnchor.constraint(equalToConstant: 16),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    package func outlineViewSelectionDidChange(_ n: Notification) {
        guard !suppressSelectionCallback else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: false)
    }

}

// MARK: - Context menu

extension SidebarViewController: NSMenuDelegate {
    package func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard workspace.rootURL != nil else { return }
        let item = item(at: outlineView.clickedRow)

        if let item, !item.isDirectory {
            let openItem = NSMenuItem(title: L10n.text("Open"), action: #selector(contextOpen(_:)), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)

            let newTabItem = NSMenuItem(title: L10n.text("Open in New Tab"), action: #selector(contextOpenInNewTab(_:)), keyEquivalent: "")
            newTabItem.target = self
            menu.addItem(newTabItem)

            menu.addItem(.separator())
        }

        for command in ExplorerCommand.allCases where item != nil || !command.needsItem {
            if command == .rename || command == .reveal { menu.addItem(.separator()) }
            let action = NSMenuItem(title: L10n.text(command.title), action: #selector(contextOperation(_:)), keyEquivalent: "")
            action.target = self
            action.representedObject = (command, item)
            menu.addItem(action)
        }
    }

    @objc private func contextOpen(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let fi = outlineView.item(atRow: row) as? FileItem, !fi.isDirectory else { return }
        sidebarDelegate?.sidebarDidSelectFile(fi.url, inNewTab: false)
    }

    @objc private func contextOperation(_ sender: NSMenuItem) {
        guard let (command, item) = sender.representedObject as? (ExplorerCommand, FileItem?) else { return }
        onOperation?(command, item)
    }
}
