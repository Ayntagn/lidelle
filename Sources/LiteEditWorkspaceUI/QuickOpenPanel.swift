import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class QuickOpenPanel: NSPanel, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    package struct Result {
        package let title: String
        package let detail: String
        package let icon: WorkspaceIconBadge
        package let open: () -> Void

        package init(title: String, detail: String, icon: WorkspaceIconBadge, open: @escaping () -> Void) {
            self.title = title
            self.detail = detail
            self.icon = icon
            self.open = open
        }
    }

    package enum Source {
        case files(WorkspaceService, open: (URL, TextPosition?) -> Void)
        case symbols(query: (String) async throws -> [Result])
        case documentSymbols
        case completions
        case commands(CommandRegistry)
        case local(placeholder: String, emptyMessage: String, search: (String) -> [Result])

        package var placeholder: String {
            switch self {
            case .files: return L10n.text("Search files by name…")
            case .symbols: return L10n.text("Search workspace symbols…")
            case .documentSymbols: return L10n.text("Search document symbols…")
            case .completions: return L10n.text("Filter completions…")
            case .commands: return L10n.text("Type a command…")
            case let .local(placeholder, _, _): return placeholder
            }
        }
    }

    private enum Match {
        case location(Result)
        case command(CommandDescriptor)
    }

    package enum Dismissal: Equatable { case cancelled, accepted, superseded }

    package var onDismiss: ((Dismissal) -> Void)?
    weak var pickerCoordinator: FloatingPickerCoordinator?
    private(set) var sourceFocus: FieldEditorFocus?
    package var surfaceMode: GlassSurfaceMode {
        get { surface.surfaceMode }
        set { surface.surfaceMode = newValue }
    }

    private let surface = GlassSurfaceView(material: .popover, blendingMode: .behindWindow, cornerRadius: 14)
    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let headerLabel = NSTextField(labelWithString: "")

    private let source: Source
    var presentsDocumentSymbols: Bool {
        if case .documentSymbols = source { return true }
        return false
    }
    private var filtered: [Match] = []
    private var localResults: [Result]?
    private var searchTask: Task<Void, Never>?

    package init(relativeTo parent: NSWindow, source: Source) {
        self.source = source
        super.init(
            contentRect: Self.frame(relativeTo: parent),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        appearanceSource = parent
        isFloatingPanel = true
        level = .floating
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false

        buildUI()
    }

    package static func localDocumentSymbolResults(for document: Document, in editor: EditorViewController,
                                                    open: @escaping (NSRange) -> Void) async -> [Result] {
        let symbols = await editor.localDocumentSymbols(for: document)
        return symbols.map { symbol in
            let icon: String
            switch symbol.kind {
            case .type: icon = "cube"
            case .method, .function: icon = "function"
            case .heading, .section: icon = "number"
            case .namespace: icon = "shippingbox"
            default: icon = "textformat"
            }
            return Result(title: symbol.name, detail: L10n.format("Line %ld", symbol.line), icon: .init(symbol: icon)) {
                open(symbol.range)
            }
        }
    }

    private static func frame(relativeTo parent: NSWindow) -> NSRect {
        let width = min(CGFloat(540), max(240, parent.frame.width - 32))
        let height = min(CGFloat(340), max(160, parent.frame.height - 72))
        let frame = NSRect(x: parent.frame.midX - width / 2, y: parent.frame.maxY - height - 60,
                           width: width, height: height)
        let anchor = NSRect(x: parent.frame.midX, y: parent.frame.maxY - 60, width: 0, height: 0)
        return FloatingPanelGeometry.clamp(frame, anchoredAt: anchor, fallback: parent)
    }

    package override var canBecomeKey: Bool { true }
    package override var canBecomeMain: Bool { false }

    package override func cancelOperation(_ sender: Any?) {
        guard (searchField.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        dismiss()
    }

    package override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, (searchField.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            dismiss()
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - UI

    private func buildUI() {
        contentView = surface
        let content = surface.contentView

        let magnifier = NSImageView()
        magnifier.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        magnifier.contentTintColor = .secondaryLabelColor
        magnifier.setAccessibilityElement(false)
        searchField.placeholderString = source.placeholder
        searchField.setAccessibilityLabel(source.placeholder)
        searchField.font = .systemFont(ofSize: 16)
        searchField.focusRingType = .none
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.textColor = .labelColor
        searchField.delegate = self
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let search = NSStackView(views: [magnifier, searchField])
        search.spacing = 10
        search.alignment = .centerY

        let separator = NSBox()
        separator.boxType = .separator
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.clipsToBounds = true
        scrollView.contentView.clipsToBounds = true
        scrollView.automaticallyAdjustsContentInsets = false

        tableView.headerView = nil
        tableView.style = .inset
        tableView.backgroundColor = .clear
        if case .commands = source {
            tableView.rowHeight = 32
        } else {
            tableView.rowHeight = 40
        }
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.intercellSpacing = .zero
        tableView.setAccessibilityLabel(L10n.text("Search results"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Result"))
        column.isEditable = false
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        if case .commands = source {
            tableView.action = #selector(rowClicked)
        } else {
            tableView.doubleAction = #selector(rowClicked)
        }
        scrollView.documentView = tableView

        headerLabel.font = Theme.uiFontSmall
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.lineBreakMode = .byTruncatingTail

        for subview in [search, separator, scrollView, headerLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            search.heightAnchor.constraint(equalToConstant: 36),
            magnifier.widthAnchor.constraint(equalToConstant: 21),
            magnifier.heightAnchor.constraint(equalToConstant: 21),

            separator.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 5),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 3),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 5),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -5),
            scrollView.bottomAnchor.constraint(equalTo: headerLabel.topAnchor, constant: -3),

            headerLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            headerLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            headerLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            headerLabel.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    // MARK: - Public

    package func present(in parent: NSWindow) {
        present(in: parent, restoring: FieldEditorFocus.capture(in: parent))
    }

    func present(in parent: NSWindow, restoring focus: FieldEditorFocus?) {
        appearanceSource = parent
        sourceFocus = focus
        setFrame(Self.frame(relativeTo: parent), display: false)
        searchField.stringValue = ""
        applyFilter("")
        parent.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(searchField)
    }

    package func refreshCommands() {
        guard isVisible, case .commands = source else { return }
        applyFilter(searchField.stringValue)
    }

    package func refreshFiles() {
        guard isVisible, case .files = source else { return }
        applyFilter(searchField.stringValue)
    }

    package static func fileQuery(_ query: String) -> (name: String, position: TextPosition?) {
        func split(_ value: Substring) -> (Substring, Int)? {
            guard let separator = value.lastIndex(of: ":"), separator != value.startIndex else { return nil }
            let suffix = value[value.index(after: separator)...]
            guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(suffix), number > 0 else { return nil }
            return (value[..<separator], number)
        }
        guard let (name, last) = split(query[...]) else { return (query, nil) }
        if let (base, line) = split(name) {
            return (String(base), TextPosition(line: line - 1, utf16Column: last - 1))
        }
        return (String(name), TextPosition(line: last - 1, utf16Column: 0))
    }

    private func applyFilter(_ query: String) {
        searchTask?.cancel()
        switch source {
        case let .files(workspace, open):
            guard workspace.rootURL != nil else {
                show([], message: L10n.text("Open a folder (⌘⌥O) to search its files."))
                return
            }
            workspace.prepareFileIndex()
            let parsed = Self.fileQuery(query)
            let literal = parsed.position == nil ? [] : workspace.fileIndex.filter {
                $0.relative == query || $0.url.lastPathComponent == query
            }
            let entries = literal.isEmpty ? workspace.rankedFiles(matching: parsed.name) : Array(literal.prefix(100))
            let position = literal.isEmpty ? parsed.position : nil
            let results = entries.map { entry in
                Result(title: entry.url.lastPathComponent, detail: entry.relative,
                       icon: workspaceFileIcon(entry.url), open: { open(entry.url, position) })
            }
            let total = workspace.fileIndex.count
            let label = query.isEmpty ? L10n.count(total, singular: "%ld file", plural: "%ld files")
                : L10n.format("%ld of %ld files", results.count, total)
            show(results.map(Match.location), message: label)
        case let .symbols(search):
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                show([], message: L10n.text("Enter a symbol name to search."))
                return
            }
            show([], message: L10n.text("Searching workspace…"))
            searchTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    let results = try await search(query)
                    try Task.checkCancellation()
                    self?.show(results.map(Match.location),
                               message: results.isEmpty ? L10n.text("No matching symbols.") : L10n.count(results.count, singular: "%ld symbol", plural: "%ld symbols"))
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.show([], message: error.localizedDescription)
                }
            }
        case .documentSymbols, .completions:
            let documentSymbols: Bool
            if case .documentSymbols = source { documentSymbols = true } else { documentSymbols = false }
            guard let localResults else {
                show([], message: L10n.text(documentSymbols ? "Loading document symbols…" : "Loading completions…"))
                return
            }
            let results = Self.filteredResults(localResults, query: query)
            let message: String
            if documentSymbols {
                message = results.isEmpty ? L10n.text("No matching symbols.")
                    : L10n.count(results.count, singular: "%ld symbol", plural: "%ld symbols")
            } else {
                message = results.isEmpty ? L10n.text("No matching completions.")
                    : L10n.count(results.count, singular: "%ld completion", plural: "%ld completions")
            }
            show(results.map(Match.location), message: message)
        case let .commands(commands):
            let results = commands.searchCommands(query: query)
            let message = results.isEmpty ? L10n.text("No matching commands.") : L10n.count(results.count, singular: "%ld command", plural: "%ld commands")
            show(results.map(Match.command), message: message)
        case let .local(_, emptyMessage, search):
            let results = search(query)
            show(results.map(Match.location), message: results.isEmpty ? emptyMessage : "")
        }
    }

    package func setLocalResults(_ results: [Result]) {
        localResults = results
        applyFilter(searchField.stringValue)
    }

    package static func filteredResults(_ results: [Result], query: String, includeDetail: Bool = false) -> [Result] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        let terms = query.folding(options: options, locale: .current).split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return results }
        return results.enumerated().compactMap { index, result -> (Int, Int, Result)? in
            let name = result.title.folding(options: options, locale: .current)
            let detail = includeDetail ? result.detail.folding(options: options, locale: .current) : ""
            var score = 0
            for term in terms {
                if name == term { score += 3 }
                else if name.hasPrefix(term) { score += 2 }
                else if name.contains(term) { score += 1 }
                else if detail.contains(term) { continue }
                else {
                    var cursor = term.startIndex
                    let searchable = includeDetail ? name + " " + detail : name
                    for character in searchable where character == term[cursor] {
                        term.formIndex(after: &cursor)
                        if cursor == term.endIndex { break }
                    }
                    guard cursor == term.endIndex else { return nil }
                }
            }
            return (score, index, result)
        }.sorted { ($0.0, -$0.1) > ($1.0, -$1.1) }.map(\.2)
    }

    private func show(_ results: [Match], message: String) {
        filtered = results
        headerLabel.stringValue = message
        tableView.reloadData()
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
    }

    // MARK: - Actions

    package var resultTitles: [String] {
        filtered.map {
            switch $0 {
            case .location(let result): return result.title
            case .command(let command): return command.title
            }
        }
    }

    package func confirmSelection(at row: Int) {
        guard filtered.indices.contains(row) else { return }
        switch filtered[row] {
        case let .location(result):
            dismiss(.accepted)
            result.open()
        case let .command(command):
            guard case let .commands(commands) = source else { return }
            guard commands.isEnabled(command.id) else {
                applyFilter(searchField.stringValue)
                return
            }
            if command.id != .commandPalette { dismiss(.accepted) }
            commands.execute(command.id)
        }
    }

    package func dismiss(_ outcome: Dismissal = .cancelled) {
        searchTask?.cancel()
        searchTask = nil
        guard let parent else {
            if isVisible { orderOut(nil) }
            return
        }
        let restoreKeyWindow = isKeyWindow && outcome != .superseded
        let restoreFocus = outcome == .cancelled
            && (isKeyWindow || parent.isKeyWindow || (NSApp.keyWindow == nil && !parent.isVisible))
        let coordinator = pickerCoordinator
        let focus = sourceFocus
        sourceFocus = nil
        pickerCoordinator = nil
        coordinator?.didDismiss(self)
        parent.removeChildWindow(self)
        orderOut(nil)
        if case .files = source { show([], message: "") }
        if restoreKeyWindow { parent.makeKey() }
        if restoreFocus {
            if let coordinator { coordinator.restoreSource(focus, in: parent) }
            else { _ = focus?.restore(in: parent) }
        }
        onDismiss?(outcome)
    }

    @objc private func rowClicked() {
        confirmSelection(at: tableView.clickedRow)
    }

    // MARK: - NSTextFieldDelegate

    package func controlTextDidChange(_ n: Notification) {
        applyFilter(searchField.stringValue)
    }

    package func control(_ control: NSControl, textView tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard !tv.hasMarkedText() else { return false }
        if sel == #selector(insertNewline(_:)) {
            confirmSelection(at: tableView.selectedRow)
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

    package func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    // MARK: - NSTableViewDelegate

    package func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard filtered.indices.contains(row) else { return nil }
        switch filtered[row] {
        case let .location(entry):
            let id = NSUserInterfaceItemIdentifier("quickOpenResult")
            let cell = (tv.makeView(withIdentifier: id, owner: nil) as? QuickOpenResultCell) ?? QuickOpenResultCell()
            cell.identifier = id
            cell.update(entry)
            return cell
        case let .command(command):
            let id = NSUserInterfaceItemIdentifier("commandPaletteResult")
            let cell = (tv.makeView(withIdentifier: id, owner: nil) as? CommandPaletteResultCell) ?? CommandPaletteResultCell()
            cell.identifier = id
            cell.update(command)
            return cell
        }
    }
}

package final class QuickOpenResultCell: NSTableCellView {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")

    package override init(frame: NSRect) {
        super.init(frame: frame)
        imageView = icon
        textField = name
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        path.font = Theme.uiFontSmall
        path.textColor = NSColor.labelColor.withAlphaComponent(0.78)
        path.lineBreakMode = .byTruncatingMiddle

        let labels = NSStackView(views: [name, path])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        for child in [icon, labels] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            icon.heightAnchor.constraint(equalToConstant: 17),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor),
            path.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor),
        ])
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package func update(_ result: QuickOpenPanel.Result) {
        result.icon.apply(to: icon, size: 14)
        name.stringValue = result.title
        path.stringValue = result.detail
        toolTip = result.detail
    }

    package override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let emphasized = backgroundStyle == .emphasized
            name.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
            path.textColor = name.textColor?.withAlphaComponent(0.78)
        }
    }
}

private final class CommandPaletteResultCell: NSTableCellView {
    private let category = CommandPaletteBadge()
    private let title = NSTextField(labelWithString: "")
    private let shortcut = CommandPaletteBadge()

    override init(frame: NSRect) {
        super.init(frame: frame)
        textField = title
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        shortcut.label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)

        let row = NSStackView(views: [category, title, shortcut])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = 9
        row.alignment = .centerY
        row.detachesHiddenViews = true
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ command: CommandDescriptor) {
        category.label.stringValue = command.category
        title.stringValue = command.title
        shortcut.label.stringValue = command.shortcutDisplay ?? ""
        shortcut.isHidden = command.shortcutDisplay == nil
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let highlighted = backgroundStyle == .emphasized
            title.textColor = highlighted ? .alternateSelectedControlTextColor : .labelColor
            for badge in [category, shortcut] {
                badge.label.textColor = highlighted ? .alternateSelectedControlTextColor : .secondaryLabelColor
                badge.fillColor = (highlighted ? NSColor.alternateSelectedControlTextColor : .labelColor)
                    .withAlphaComponent(0.09)
            }
        }
    }
}

private final class CommandPaletteBadge: AppearanceBackgroundView {
    let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        fillColor = NSColor.labelColor.withAlphaComponent(0.09)
        label.textColor = .secondaryLabelColor
        label.font = Theme.uiFontSmall
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
