import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
package final class DelimitedTablePreview: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    package let table = DelimitedTableView()
    package let truncationLabel = NSTextField(labelWithString: L10n.text("Preview truncated. Open Source to see the full data."))
    package let scroll = NSScrollView()

    private let data: DelimitedTableParser.Table
    private let delimiter: DelimitedTableParser.Delimiter
    private let numberColumn = NSUserInterfaceItemIdentifier("rowNumber")
    private var sortedRows: [Int]?
    private var sorting: Task<Void, Never>?
    private var copyCellItem: NSMenuItem!
    private var copyRowItem: NSMenuItem!

    package init(_ data: DelimitedTableParser.Table, delimiter: DelimitedTableParser.Delimiter) {
        self.data = data
        self.delimiter = delimiter
        super.init(frame: .zero)
        makeTable()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshFontSize),
                                               name: ThemeManager.editorFontDidChangeNotification, object: nil)
        let banner = NSStackView(views: [truncationLabel])
        banner.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        truncationLabel.lineBreakMode = .byTruncatingTail
        truncationLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        truncationLabel.textColor = .secondaryLabelColor
        truncationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        truncationLabel.isHidden = !data.isTruncated
        banner.isHidden = !data.isTruncated
        let stack = NSStackView(views: [banner, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    deinit { sorting?.cancel() }

    package func cancelSorting() { sorting?.cancel() }

    private func makeTable() {
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = Theme.editorFontSize + 9
        table.setAccessibilityLabel(L10n.text("Table Preview"))
        addColumn(numberColumn, title: "#", width: 60)
        for index in 0..<data.columnCount {
            addColumn(NSUserInterfaceItemIdentifier(String(index)), title: L10n.format("Column %ld", index + 1), width: 150)
        }
        table.dataSource = self
        table.delegate = self
        table.onCopy = { [weak self] in self?.copySelectedRow(nil) }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        copyCellItem = menu.addItem(withTitle: L10n.text("Copy Cell"), action: #selector(copySelectedCell), keyEquivalent: "")
        copyRowItem = menu.addItem(withTitle: L10n.text("Copy Row"), action: #selector(copySelectedRow), keyEquivalent: "")
        copyCellItem.target = self
        copyRowItem.target = self
        table.menu = menu
        scroll.documentView = table
    }

    private func addColumn(_ id: NSUserInterfaceItemIdentifier, title: String, width: CGFloat) {
        let column = NSTableColumn(identifier: id)
        column.title = title
        column.width = width
        column.minWidth = 42
        column.isEditable = false
        column.resizingMask = .userResizingMask
        column.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
        table.addTableColumn(column)
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { data.rows.count }

    package func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, data.rows.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("tableValue")
        let label = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? NSTextField(labelWithString: "")
        label.identifier = id
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        let isRowNumber = column.identifier == numberColumn
        label.alignment = isRowNumber ? .right : .left
        label.textColor = isRowNumber ? .secondaryLabelColor : .labelColor
        label.font = isRowNumber ? .monospacedDigitSystemFont(ofSize: Theme.lineNumFont.pointSize, weight: .regular)
            : .systemFont(ofSize: Theme.editorFontSize - 1)
        label.stringValue = value(at: row, identifier: column.identifier)
        return label
    }

    @objc private func refreshFontSize() {
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        let oldStride = table.rowHeight + table.intercellSpacing.height
        table.rowHeight = Theme.editorFontSize + 9
        let newStride = table.rowHeight + table.intercellSpacing.height
        origin.y *= newStride / oldStride
        table.reloadData()
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    package func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        sorting?.cancel()
        guard let sort = tableView.sortDescriptors.first, let key = sort.key else {
            sortedRows = nil
            tableView.reloadData()
            return
        }
        let rows = data.rows
        let column = Int(key)
        let ascending = sort.ascending
        sorting = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                guard let column else { return ascending ? Array(rows.indices) : Array(rows.indices.reversed()) }
                var comparisons = 0
                return try rows.indices.sorted { lhs, rhs in
                    comparisons += 1
                    if comparisons & 1023 == 0 { try Task.checkCancellation() }
                    let a = rows[lhs].indices.contains(column) ? rows[lhs][column] : ""
                    let b = rows[rhs].indices.contains(column) ? rows[rhs][column] : ""
                    let comparison = a.localizedStandardCompare(b)
                    if comparison == .orderedSame { return lhs < rhs }
                    return comparison == (ascending ? .orderedAscending : .orderedDescending)
                }
            }
            let ordered = try? await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, let self, let ordered else { return }
            self.sortedRows = ordered
            self.table.deselectAll(nil)
            self.table.reloadData()
        }
    }

    private func sourceIndex(for row: Int) -> Int { sortedRows?[row] ?? row }

    private func value(at row: Int, identifier: NSUserInterfaceItemIdentifier) -> String {
        let index = sourceIndex(for: row)
        if identifier == numberColumn { return String(index + 1) }
        let values = data.rows[index]
        guard let column = Int(identifier.rawValue), values.indices.contains(column) else { return "" }
        return values[column]
    }

    package func menuNeedsUpdate(_ menu: NSMenu) {
        copyCellItem.isEnabled = data.rows.indices.contains(table.contextRow) && table.tableColumns.indices.contains(table.contextColumn)
        copyRowItem.isEnabled = data.rows.indices.contains(table.contextRow)
    }

    @objc private func copySelectedCell() {
        guard data.rows.indices.contains(table.contextRow), table.tableColumns.indices.contains(table.contextColumn) else { return }
        copy(value(at: table.contextRow, identifier: table.tableColumns[table.contextColumn].identifier))
    }

    @objc private func copySelectedRow(_ sender: NSMenuItem?) {
        let row = sender == nil ? table.selectedRow : table.contextRow
        guard data.rows.indices.contains(row) else { return }
        let separator = Character(UnicodeScalar(delimiter.rawValue))
        let values = data.rows[sourceIndex(for: row)].map { value -> String in
            let quoted = value.utf8.contains { $0 == delimiter.rawValue || $0 == 34 || $0 == 10 || $0 == 13 }
            return quoted ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
        }
        copy(values.joined(separator: String(separator)))
    }

    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

package final class DelimitedTableView: NSTableView {
    package var onCopy: (() -> Void)?
    package private(set) var contextRow = -1
    package private(set) var contextColumn = -1

    package override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        contextRow = row(at: point)
        contextColumn = column(at: point)
        return super.menu(for: event)
    }

    @objc package func copy(_ sender: Any?) { onCopy?() }
}
