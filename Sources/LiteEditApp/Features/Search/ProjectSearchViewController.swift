import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class ProjectSearchViewController: NSViewController, NSSearchFieldDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Item: NSObject, @unchecked Sendable {
        enum Kind: Sendable {
            case folder
            case file(URL)
            case match(URL, WorkspaceSearchLineMatch, NSRange, path: String?)
        }

        let title: String
        let kind: Kind
        let children: [Item]

        init(_ title: String, kind: Kind, children: [Item] = []) {
            self.title = title
            self.kind = kind
            self.children = children
        }
    }

    private final class Folder {
        let name: String
        var directories: [Folder] = []
        var childrenByName: [String: Folder] = [:]
        var files: [Item] = []

        init(_ name: String) { self.name = name }

        func child(_ name: String) -> Folder {
            if let child = childrenByName[name] { return child }
            let child = Folder(name)
            childrenByName[name] = child
            directories.append(child)
            return child
        }

        var items: [Item] {
            directories.map { Item($0.name, kind: .folder, children: $0.items) } + files
        }
    }

    private struct ResultLayout: Sendable {
        let items: [Item]
        let matches: Int

        static func build(from results: [WorkspaceSearchFileResult], tree: Bool) throws -> Self {
            let root = Folder("")
            var list: [Item] = []
            var count = 0
            for file in results {
                try Task.checkCancellation()
                var matches: [Item] = []
                for line in file.matches {
                    try Task.checkCancellation()
                    for range in line.ranges {
                        let path = tree ? nil : file.relativePath
                        matches.append(Item(line.preview, kind: .match(file.fileURL, line, range, path: path)))
                    }
                    count += line.ranges.count
                }
                if tree {
                    let components = file.relativePath.split(separator: "/").map(String.init)
                    let parent = components.dropLast().reduce(root) { $0.child($1) }
                    parent.files.append(Item(components.last ?? file.relativePath, kind: .file(file.fileURL), children: matches))
                } else {
                    list.append(contentsOf: matches)
                }
            }
            return ResultLayout(items: tree ? root.items : list, matches: count)
        }
    }

    private let query = NSSearchField()
    private let options = NSSegmentedControl(labels: ["Aa", ".*"], trackingMode: .selectAny, target: nil, action: nil)
    private let presentation = NSSegmentedControl(labels: [L10n.text("Tree"), L10n.text("List")], trackingMode: .selectOne, target: nil, action: nil)
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let outline = SearchResultsOutlineView()
    private let service = WorkspaceSearchService()
    private let openMatch: (URL, WorkspaceSearchLineMatch, NSRange) -> Void
    private var root: URL?
    private var searchTask: Task<Void, Never>?
    private var layoutTask: Task<Void, Never>?
    private var results: [WorkspaceSearchFileResult] = []
    private var items: [Item] = []

    init(openMatch: @escaping (URL, WorkspaceSearchLineMatch, NSRange) -> Void) {
        self.openMatch = openMatch
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = NSView()
        view = container
        query.placeholderString = L10n.text("Search project")
        query.setAccessibilityLabel(L10n.text("Search project"))
        query.sendsSearchStringImmediately = false
        query.sendsWholeSearchString = true
        query.delegate = self
        query.target = self
        query.action = #selector(searchNow)

        options.controlSize = .small
        options.target = self
        options.action = #selector(searchNow)
        options.setAccessibilityLabel(L10n.text("Search options"))
        options.setToolTip(L10n.text("Match case"), forSegment: 0)
        options.setToolTip(L10n.text("Regular expression"), forSegment: 1)
        options.setWidth(25, forSegment: 0)
        options.setWidth(25, forSegment: 1)
        presentation.controlSize = .small
        presentation.selectedSegment = 0
        presentation.target = self
        presentation.action = #selector(changePresentation)
        presentation.setAccessibilityLabel(L10n.text("Result layout"))
        for (index, symbol) in ["list.bullet.indent", "list.bullet"].enumerated() {
            let label = presentation.label(forSegment: index)
            presentation.setToolTip(label, forSegment: index)
            presentation.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: label), forSegment: index)
            presentation.setLabel("", forSegment: index)
            presentation.setWidth(26, forSegment: index)
        }

        let spacer = NSView()
        let controls = NSStackView(views: [options, spacer, presentation])
        controls.spacing = 6
        summary.font = Theme.uiFontSmall
        summary.textColor = .secondaryLabelColor
        summary.maximumNumberOfLines = 3

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.headerView = nil
        outline.rowHeight = 24
        outline.indentationPerLevel = 12
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(openSelected)
        outline.doubleAction = #selector(expandSelected)
        outline.onActivate = { [weak self] in self?.openSelected() }
        outline.setAccessibilityLabel(L10n.text("Project search results"))

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let separator = NSBox()
        separator.boxType = .separator
        for child in [query, controls, summary, separator, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        NSLayoutConstraint.activate([
            query.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            query.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            query.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            controls.topAnchor.constraint(equalTo: query.bottomAnchor, constant: 6),
            controls.leadingAnchor.constraint(equalTo: query.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: query.trailingAnchor),
            summary.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 7),
            summary.leadingAnchor.constraint(equalTo: query.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: query.trailingAnchor),
            separator.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 6),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        updateSummary()
    }

    func setRoot(_ url: URL?) {
        root = url
        scheduleSearch()
    }

    func focusSearch() {
        view.window?.makeFirstResponder(query)
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        layoutTask?.cancel()
        layoutTask = nil
    }

    func scheduleSearch() {
        guard isViewLoaded else { return }
        runSearch(debounced: true)
    }

    func controlTextDidChange(_ notification: Notification) {
        scheduleSearch()
    }

    @objc private func searchNow() {
        runSearch(debounced: false)
    }

    private func runSearch(debounced: Bool) {
        cancelSearch()
        let text = query.stringValue
        results = []
        items = []
        outline.reloadData()
        guard let root, !text.isEmpty else {
            updateSummary(matches: 0)
            return
        }
        let caseSensitive = options.isSelected(forSegment: 0)
        let useRegex = options.isSelected(forSegment: 1)
        let service = self.service
        summary.textColor = .secondaryLabelColor
        summary.stringValue = L10n.text("Searching…")
        searchTask = Task { [weak self] in
            do {
                if debounced { try await Task.sleep(nanoseconds: 250_000_000) }
                let results = try await service.search(root: root, query: text, caseSensitive: caseSensitive, useRegex: useRegex)
                try Task.checkCancellation()
                self?.results = results
                self?.rebuildResults()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.summary.textColor = .systemOrange
                self?.summary.stringValue = error.localizedDescription
            }
        }
    }

    private func updateSummary(matches: Int = 0) {
        summary.textColor = .secondaryLabelColor
        if root == nil {
            summary.stringValue = L10n.text("Open a folder to search.")
        } else if query.stringValue.isEmpty {
            summary.stringValue = ""
        } else {
            summary.stringValue = L10n.format("%@ in %@", L10n.count(matches, singular: "%ld match", plural: "%ld matches"),
                                         L10n.count(results.count, singular: "%ld file", plural: "%ld files"))
        }
    }

    @objc private func changePresentation() {
        if !results.isEmpty { rebuildResults() }
    }

    private func rebuildResults() {
        layoutTask?.cancel()
        let tree = presentation.selectedSegment == 0
        let results = self.results
        let worker = Task.detached(priority: .userInitiated) {
            try ResultLayout.build(from: results, tree: tree)
        }
        layoutTask = Task { [weak self] in
            await withTaskCancellationHandler {
                guard let layout = try? await worker.value, !Task.isCancelled, let self else { return }
                self.items = layout.items
                self.outline.reloadData()
                // Large result sets stay collapsed so AppKit creates rows on demand.
                if tree, layout.matches <= 250 { self.outline.expandItem(nil, expandChildren: true) }
                self.updateSummary(matches: layout.matches)
            } onCancel: {
                worker.cancel()
            }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? items.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children[index] ?? items[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        if let item = item as? Item, case .match(_, _, _, .some) = item.kind { return 36 }
        return 24
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let id = NSUserInterfaceItemIdentifier("searchResultCell")
        let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? SearchResultCell) ?? SearchResultCell()
        cell.identifier = id
        let label = cell.label
        label.lineBreakMode = .byTruncatingTail
        label.font = Theme.uiFont
        label.maximumNumberOfLines = 1
        label.toolTip = item.title
        let badge: WorkspaceIconBadge?
        switch item.kind {
        case .folder, .file:
            label.stringValue = item.title
            label.textColor = Theme.sidebarText
            if case let .file(url) = item.kind { badge = workspaceFileIcon(url) }
            else { badge = .folder }
        case let .match(url, line, range, path):
            badge = path == nil ? nil : workspaceFileIcon(url)
            let position = "\(line.lineNumber):\(range.location + 1)"
            let prefix = path.map { "\($0):\(position)\n" } ?? "\(position)  "
            let preview = line.preview as NSString
            let start = max(0, range.location - 12)
            let end = min(preview.length, max(NSMaxRange(range), range.location + 100))
            let slice = preview.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
            let leading = slice.location == 0 ? "" : "…"
            let trailing = NSMaxRange(slice) == preview.length ? "" : "…"
            let snippet = leading + preview.substring(with: slice) + trailing
            let text = NSMutableAttributedString(string: prefix + snippet, attributes: [
                .font: Theme.lineNumFont, .foregroundColor: Theme.sidebarText,
            ])
            text.addAttribute(.foregroundColor, value: Theme.gutterText, range: NSRange(location: 0, length: prefix.utf16.count))
            text.addAttribute(.backgroundColor, value: Theme.selection,
                              range: NSRange(location: prefix.utf16.count + leading.utf16.count + range.location - slice.location,
                                             length: range.length))
            if path != nil { label.maximumNumberOfLines = 2 }
            label.toolTip = prefix + line.preview
            label.attributedStringValue = text
        }
        cell.setBadge(badge)
        return cell
    }

    @objc private func openSelected() {
        let row = outline.selectedRow
        guard row >= 0, let item = outline.item(atRow: row) as? Item,
              case let .match(url, line, range, _) = item.kind else { return }
        openMatch(url, line, range)
    }

    @objc private func expandSelected() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row), outline.isExpandable(item) else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }
}

private final class SearchResultCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let row = NSStackView(views: [icon, label])
        row.alignment = .centerY
        row.spacing = 5
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.setAccessibilityElement(false)
        addSubview(row)
        textField = label
        imageView = icon
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setBadge(_ badge: WorkspaceIconBadge?) {
        icon.isHidden = badge == nil
        badge?.apply(to: icon)
    }
}

@MainActor
private final class SearchResultsOutlineView: NSOutlineView {
    var onActivate: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.characters == "\r" || event.characters == "\u{3}" {
            onActivate?()
        } else {
            super.keyDown(with: event)
        }
    }
}
