import AppKit
import LiteEditCore
import LiteEditEditor

final class QuickOpenPanel: NSPanel, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Result {
        let title: String
        let detail: String
        let icon: String
        let open: () -> Void
    }

    enum Source {
        case files(WorkspaceService, open: (URL) -> Void)
        case symbols(query: (String) async throws -> [Result])

        var placeholder: String {
            switch self {
            case .files: return "Search files by name…"
            case .symbols: return "Search workspace symbols…"
            }
        }
    }

    var onDismiss: (() -> Void)?

    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let headerLabel = NSTextField(labelWithString: "")

    private let source: Source
    private var filtered: [Result] = []
    private var searchTask: Task<Void, Never>?

    init(relativeTo parent: NSWindow, source: Source) {
        self.source = source
        super.init(
            contentRect: Self.frame(relativeTo: parent),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false

        buildUI()
    }

    private static func frame(relativeTo parent: NSWindow) -> NSRect {
        let width: CGFloat = 520
        let height: CGFloat = 340
        return NSRect(x: parent.frame.midX - width / 2, y: parent.frame.maxY - height - 60,
                      width: width, height: height)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            dismiss()
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - UI

    private func buildUI() {
        let cv = AppearanceBackgroundView(fillColor: Theme.sidebarBg)
        contentView = cv
        cv.layer?.cornerRadius = 8
        cv.layer?.masksToBounds = true
        cv.outlineColor = Theme.border
        cv.layer?.borderWidth = 1

        searchField.placeholderString = source.placeholder
        searchField.setAccessibilityLabel(source.placeholder)
        searchField.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        searchField.focusRingType = .none
        searchField.isBordered = false
        searchField.backgroundColor = Theme.background
        searchField.textColor = Theme.foreground
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(searchField)

        let sep = AppearanceBackgroundView(fillColor: Theme.border)
        sep.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(sep)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        cv.addSubview(scrollView)

        tableView.headerView = nil
        tableView.backgroundColor = Theme.sidebarBg
        tableView.rowHeight = 28
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = []

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("File"))
        col.isEditable = false
        tableView.addTableColumn(col)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)

        scrollView.documentView = tableView

        headerLabel.font = Theme.uiFontSmall
        headerLabel.textColor = Theme.statusText
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(headerLabel)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: cv.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -14),
            searchField.heightAnchor.constraint(equalToConstant: 28),

            sep.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            sep.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: sep.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: headerLabel.topAnchor, constant: -2),

            headerLabel.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 14),
            headerLabel.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -14),
            headerLabel.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -6),
            headerLabel.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    // MARK: - Public

    func present(in parent: NSWindow) {
        setFrame(Self.frame(relativeTo: parent), display: false)
        searchField.stringValue = ""
        applyFilter("")
        parent.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(searchField)
    }

    private func applyFilter(_ query: String) {
        searchTask?.cancel()
        switch source {
        case let .files(workspace, open):
            guard workspace.rootURL != nil else {
                show([], message: "Open a folder (⌘⌥O) to search its files.")
                return
            }
            let entries = workspace.rankedFiles(matching: query)
            let results = entries.map { entry in
                Result(title: entry.url.lastPathComponent, detail: entry.relative,
                       icon: workspaceFileIcon(entry.url), open: { open(entry.url) })
            }
            let total = workspace.fileIndex.count
            let label = query.isEmpty ? "\(total) file\(total == 1 ? "" : "s")" : "\(results.count) of \(total) files"
            show(results, message: label)
        case let .symbols(search):
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                show([], message: "Enter a symbol name to search.")
                return
            }
            show([], message: "Searching workspace…")
            searchTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    let results = try await search(query)
                    try Task.checkCancellation()
                    self?.show(results, message: results.isEmpty ? "No matching symbols." : "\(results.count) symbols")
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.show([], message: error.localizedDescription)
                }
            }
        }
    }

    private func show(_ results: [Result], message: String) {
        filtered = results
        headerLabel.stringValue = message
        tableView.reloadData()
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
    }

    // MARK: - Actions

    private func confirmSelection() {
        let row = tableView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        let result = filtered[row]
        dismiss()
        result.open()
    }

    func dismiss() {
        searchTask?.cancel()
        searchTask = nil
        parent?.removeChildWindow(self)
        orderOut(nil)
        onDismiss?()
    }

    @objc private func rowDoubleClicked() {
        confirmSelection()
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ n: Notification) {
        applyFilter(searchField.stringValue)
    }

    func control(_ control: NSControl, textView tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(insertNewline(_:)) {
            confirmSelection()
            return true
        }
        if sel == #selector(cancelOperation(_:)) {
            dismiss()
            return true
        }
        if sel == #selector(moveUp(_:)) {
            guard !filtered.isEmpty else { return true }
            let row = max(tableView.selectedRow - 1, 0)
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            return true
        }
        if sel == #selector(moveDown(_:)) {
            let row = min(tableView.selectedRow + 1, filtered.count - 1)
            if row >= 0 {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                tableView.scrollRowToVisible(row)
            }
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard row < filtered.count else { return nil }
        let entry = filtered[row]

        let cell = NSTableCellView()
        cell.wantsLayer = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: entry.icon, accessibilityDescription: nil)
        icon.contentTintColor = Theme.sidebarText
        icon.imageScaling = .scaleProportionallyDown

        let nameLabel = NSTextField(labelWithString: entry.title)
        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = Theme.foreground
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let pathLabel = NSTextField(labelWithString: entry.detail)
        pathLabel.font = Theme.uiFontSmall
        pathLabel.textColor = Theme.statusText
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(icon)
        cell.addSubview(nameLabel)
        cell.addSubview(pathLabel)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            nameLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            nameLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            pathLabel.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
            pathLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
            pathLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        nameLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        return cell
    }

    func tableView(_ tv: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        QuickOpenRowView()
    }

}

// MARK: - Custom row view for themed selection

private final class QuickOpenRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        if isSelected {
            Theme.selection.setFill()
            let path = NSBezierPath(rect: bounds)
            path.fill()

            Theme.accent.withAlphaComponent(0.8).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 3, height: bounds.height)).fill()
        }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .emphasized }
}
