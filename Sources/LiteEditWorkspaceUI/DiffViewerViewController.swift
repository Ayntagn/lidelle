import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI

package struct DiffSection: Sendable {
    package let file: FileDiff
    let staged: Bool
    let apply: (@MainActor @Sendable (_ hunk: Int, _ lines: IndexSet?) -> Void)?

    package var path: String { file.newPath ?? file.oldPath ?? L10n.text("File") }
    var canApplyHunks: Bool { apply != nil }

    package init(file: FileDiff, staged: Bool = false,
                 apply: (@MainActor @Sendable (_ hunk: Int, _ lines: IndexSet?) -> Void)? = nil) {
        self.file = file
        self.staged = staged
        self.apply = apply
    }
}

@MainActor
package final class DiffViewerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    package enum ReviewFilter: Int, CaseIterable {
        case all, staged, unstaged

        var title: String {
            switch self {
            case .all: return L10n.text("All")
            case .staged: return L10n.text("Staged")
            case .unstaged: return L10n.text("Unstaged")
            }
        }

        func includes(_ section: DiffSection) -> Bool {
            self == .all || section.staged == (self == .staged)
        }
    }

    private struct FileStart: Sendable {
        let path: String
        let row: Int
    }

    private struct HunkID: Hashable, Sendable {
        let section: Int
        let hunk: Int
    }

    private enum Row: Sendable {
        case file(DiffSection)
        case hunk(HunkID, DiffSection, DiffHunk)
        case split(DiffRow, HunkID?)
        case unified(DiffLine, HunkID?, lineIndex: Int?)
        case note(String)

        static func build(sections: [DiffSection], sideBySide: Bool) throws
            -> (rows: [Row], longestLine: Int, files: [FileStart]) {
            var rows: [Row] = []
            var longestLine = 0
            var files: [FileStart] = []
            for (sectionIndex, section) in sections.enumerated() {
                try Task.checkCancellation()
                if files.last?.path != section.path {
                    files.append(FileStart(path: section.path, row: rows.count))
                }
                rows.append(.file(section))
                if section.file.hunks.isEmpty {
                    rows.append(.note(section.file.isBinary ? L10n.text("Binary file") : L10n.text("File metadata changed")))
                }
                for (hunkIndex, hunk) in section.file.hunks.enumerated() {
                    try Task.checkCancellation()
                    let id = HunkID(section: sectionIndex, hunk: hunkIndex)
                    let selectable = section.canApplyHunks ? id : nil
                    rows.append(.hunk(id, section, hunk))
                    for line in hunk.lines {
                        longestLine = max(longestLine, line.text.utf16.count)
                    }
                    if sideBySide {
                        rows.append(contentsOf: hunk.sideBySideRows.map { .split($0, selectable) })
                    } else {
                        rows.append(contentsOf: hunk.lines.enumerated().map { index, line in
                            .unified(line, selectable, lineIndex: line.kind == .addition || line.kind == .deletion ? index : nil)
                        })
                    }
                }
            }
            return (rows, longestLine, files)
        }
    }

    package static let additionLineColor = Theme.dynamic(0xEAF7ED, 0x22352A)
    package static let deletionLineColor = Theme.dynamic(0xFDEEEF, 0x3A282C)
    package static let additionWordColor = Theme.dynamic(0xBDEBC7, 0x325944)
    package static let deletionWordColor = Theme.dynamic(0xF7C9CC, 0x633A42)

    package var onClose: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let scopeLabel = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let layoutControl = NSSegmentedControl(labels: [L10n.text("Side-by-Side"), L10n.text("Unified")], trackingMode: .selectOne,
                                                   target: nil, action: nil)
    private let filterControl = NSSegmentedControl(labels: ReviewFilter.allCases.map(\.title),
                                                   trackingMode: .selectOne, target: nil, action: nil)
    private let reviewBar = NSStackView()
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
    private let scroll = NSScrollView()
    private var rows: [Row] = []
    private var sections: [DiffSection] = []
    private var renderTask: Task<Void, Never>?
    private var longestLine = 0
    private var codeRowHeight: CGFloat { ceil(Theme.editorFontSize * 1.2) + 5 }
    private var busy = false
    private var hunksReady = false
    private var awaitingSections = false
    private var readOnly = false
    private var allowsReview = false
    private var reviewFilter = ReviewFilter.all
    private var files: [FileStart] = []
    private var currentFile: String?
    private var pendingNavigation: Bool?
    package var changedFilePaths: [String] { files.map(\.path) }
    package var visibleFilePath: String? {
        let row = table.rows(in: table.visibleRect).location
        if row == NSNotFound { return currentFile ?? files.first?.path }
        return files.last(where: { $0.row <= row })?.path ?? files.first?.path
    }
    private var selectedLines: [HunkID: IndexSet] = [:]
    package var embeddedInReviewWindow = false

    package override func loadView() {
        let container = AppearanceBackgroundView(fillColor: Theme.background)
        view = container
        layoutControl.selectedSegment = 0
        let contentTop = embeddedInReviewWindow ? container.topAnchor : installHeader(in: container).bottomAnchor

        filterControl.controlSize = .small
        filterControl.selectedSegment = 0
        filterControl.setAccessibilityLabel(L10n.text("Filter changes"))
        filterControl.target = self
        filterControl.action = #selector(filterChanged)
        message.font = Theme.uiFont
        message.textColor = Theme.gutterActiveText
        message.maximumNumberOfLines = 3

        table.dataSource = self
        table.delegate = self
        table.rowHeight = codeRowHeight
        table.intercellSpacing = .zero
        table.headerView = nil
        table.backgroundColor = Theme.background
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel(L10n.text("File changes"))
        column.maxWidth = CGFloat.greatestFiniteMagnitude
        table.addTableColumn(column)

        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateWidth),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshFontSize),
                                               name: ThemeManager.editorFontDidChangeNotification, object: nil)

        for child in [message, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        reviewBar.addArrangedSubview(filterControl)
        reviewBar.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 8)
        let body = NSStackView(views: [reviewBar, message, scroll])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 0
        body.detachesHiddenViews = true
        body.setVisibilityPriority(.mustHold, for: scroll)
        body.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: contentTop),
            scroll.widthAnchor.constraint(equalTo: body.widthAnchor),
            reviewBar.widthAnchor.constraint(equalTo: body.widthAnchor),
            message.widthAnchor.constraint(equalTo: body.widthAnchor),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        message.isHidden = true
    }

    private func installHeader(in container: NSView) -> NSView {
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.foreground
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.font = Theme.uiFontSmall
        scopeLabel.textColor = Theme.gutterActiveText
        scopeLabel.lineBreakMode = .byTruncatingTail
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        layoutControl.controlSize = .small
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        layoutControl.setAccessibilityLabel(L10n.text("Diff layout"))
        for (index, symbol) in ["rectangle.split.2x1", "rectangle"].enumerated() {
            layoutControl.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
            layoutControl.setToolTip(layoutControl.label(forSegment: index), forSegment: index)
        }
        let header = NSStackView(views: [titleLabel, NSView(), scopeLabel, layoutControl])
        header.spacing = 8
        header.detachesHiddenViews = true
        let headerBackground = AppearanceBackgroundView(fillColor: .windowBackgroundColor)
        let separator = NSBox()
        separator.boxType = .separator
        for child in [header, separator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            headerBackground.addSubview(child)
        }
        headerBackground.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(headerBackground)
        NSLayoutConstraint.activate([
            headerBackground.topAnchor.constraint(equalTo: container.topAnchor),
            headerBackground.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerBackground.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerBackground.heightAnchor.constraint(equalToConstant: 38),
            header.centerYAnchor.constraint(equalTo: headerBackground.centerYAnchor),
            header.leadingAnchor.constraint(equalTo: headerBackground.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: headerBackground.trailingAnchor, constant: -8),
            separator.leadingAnchor.constraint(equalTo: headerBackground.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: headerBackground.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: headerBackground.bottomAnchor),
        ])
        return headerBackground
    }

    package func setSelection(title: String, scope: String, readOnly: Bool = false, allowsReview: Bool = false) {
        _ = view
        titleLabel.stringValue = title
        titleLabel.toolTip = title
        scopeLabel.stringValue = scope
        self.readOnly = readOnly
        self.allowsReview = allowsReview
        scopeLabel.isHidden = allowsReview
        reviewBar.isHidden = !allowsReview
        reviewFilter = .all
        filterControl.selectedSegment = reviewFilter.rawValue
        files = []
        currentFile = nil
        pendingNavigation = nil
        sections = []
        beginReload()
        rows = []
        table.reloadData()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        setMessage(L10n.text("Loading diff…"))
    }

    package func show(sections: [DiffSection]) {
        awaitingSections = false
        self.sections = sections
        render()
    }

    package func waitForRender() async { await renderTask?.value }

    package func setReviewFilter(_ filter: ReviewFilter) {
        guard allowsReview, reviewFilter != filter else { return }
        reviewFilter = filter
        filterControl.selectedSegment = filter.rawValue
        resetHunkSelection()
        rows = []
        files = []
        table.reloadData()
        if !awaitingSections { render() }
    }

    @objc private func filterChanged() {
        if let filter = ReviewFilter(rawValue: filterControl.selectedSegment) { setReviewFilter(filter) }
    }

    package func focus() { table.window?.makeFirstResponder(table) }

    package func handleNavigationKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let onClose, (event.keyCode == 53 && flags.isEmpty) || (event.keyCode == 13 && flags == .command) {
            onClose()
            return true
        }
        guard flags == [.control, .command] || flags == .option,
              event.keyCode == 125 || event.keyCode == 126 else { return false }
        navigateChangedFile(forward: event.keyCode == 125)
        return true
    }

    @discardableResult
    package func navigateChangedFile(forward: Bool) -> String? {
        guard hunksReady else { pendingNavigation = forward; return nil }
        guard !files.isEmpty else { return nil }
        let index: Int
        if let currentFile, let current = files.firstIndex(where: { $0.path == currentFile }) {
            index = (current + (forward ? 1 : files.count - 1)) % files.count
        } else {
            index = forward ? 0 : files.count - 1
        }
        let file = files[index]
        currentFile = file.path
        reveal(file)
        return file.path
    }

    private func reveal(_ file: FileStart) {
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        origin.y = table.rect(ofRow: file.row).minY
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    package func showError(_ error: Error) {
        showError(message: LocalizedIssue.message(error))
    }

    package func showError(message: String) {
        if isViewLoaded { setMessage(message, error: true) }
    }

    package func setBusy(_ busy: Bool) {
        guard self.busy != busy else { return }
        self.busy = busy
        updateHunkControls()
    }

    package func beginReload() {
        awaitingSections = true
        resetHunkSelection()
    }

    private func resetHunkSelection() {
        cancelRender()
        hunksReady = false
        selectedLines.removeAll()
        updateHunkControls()
    }

    private func updateHunkControls() {
        guard isViewLoaded else { return }
        table.enumerateAvailableRowViews { row, index in
            guard self.rows.indices.contains(index) else { return }
            for cell in row.subviews.compactMap({ $0 as? DiffHunkCell }) {
                cell.button.isEnabled = self.hunksReady && !self.busy
                if case let .hunk(id, _, _) = self.rows[index] {
                    cell.selectedButton.isEnabled = self.canApplySelection(id)
                }
            }
            for cell in row.subviews.compactMap({ $0 as? DiffCodeCell }) {
                cell.setSelectionEnabled(self.hunksReady && !self.busy, clear: !self.hunksReady)
            }
        }
    }

    private func canApplySelection(_ id: HunkID) -> Bool {
        hunksReady && !busy && selectedLines[id]?.isEmpty == false
    }

    private func toggleLine(_ line: Int, in id: HunkID, selected: Bool) {
        guard hunksReady, !busy else { return }
        if selected {
            selectedLines[id, default: []].insert(line)
        } else {
            selectedLines[id]?.remove(line)
        }
        updateHunkControls()
    }

    package func cancelRender() {
        renderTask?.cancel()
        renderTask = nil
    }

    private func setMessage(_ text: String?, error: Bool = false) {
        message.stringValue = text.map { "   " + $0 } ?? ""
        message.textColor = error ? .systemOrange : Theme.gutterActiveText
        message.isHidden = text == nil
    }

    package var isSideBySide: Bool { layoutControl.selectedSegment == 0 }

    package func toggleLayout() {
        layoutControl.selectedSegment = isSideBySide ? 1 : 0
        layoutChanged()
    }

    @objc private func layoutChanged() {
        if hunksReady { render() }
    }

    private func render() {
        cancelRender()
        let sections: [DiffSection]
        if allowsReview {
            let grouped = Dictionary(grouping: self.sections.filter(reviewFilter.includes), by: \.path)
            sections = grouped.keys.sorted().flatMap { grouped[$0] ?? [] }
        } else {
            sections = self.sections
        }
        setMessage(sections.isEmpty ? L10n.text("No changes in this diff.") : nil)
        let sideBySide = layoutControl.selectedSegment == 0
        let builder = Task.detached(priority: .userInitiated) {
            try Row.build(sections: sections, sideBySide: sideBySide)
        }
        renderTask = Task { [weak self] in
            await withTaskCancellationHandler {
                guard let result = try? await builder.value, !Task.isCancelled, let self else { return }
                self.rows = result.rows
                self.hunksReady = true
                self.files = result.files
                self.longestLine = result.longestLine
                self.scroll.hasHorizontalScroller = !sideBySide
                self.updateWidth()
                self.table.reloadData()
                if let pending = self.pendingNavigation {
                    self.pendingNavigation = nil
                    self.navigateChangedFile(forward: pending)
                } else if let file = result.files.first(where: { $0.path == self.currentFile }) {
                    self.reveal(file)
                } else {
                    self.currentFile = nil
                }
                // The user can switch layouts while the first render is in progress.
                if sideBySide != (self.layoutControl.selectedSegment == 0) { self.render() }
            } onCancel: {
                builder.cancel()
            }
        }
    }

    @objc private func updateWidth() {
        let requiredWidth = isSideBySide ? 0 : CGFloat(longestLine) * Theme.editorFont.maximumAdvancement.width
            + 136 * DiffCodeCell.gutterScale
        let width = max(scroll.contentView.bounds.width, requiredWidth)
        if abs(column.width - width) >= 1 { column.width = width }
    }

    @objc private func refreshFontSize() {
        let clip = scroll.contentView
        let top = table.rows(in: table.visibleRect).location
        var origin = clip.bounds.origin
        let fraction: CGFloat
        if top != NSNotFound {
            let row = table.rect(ofRow: top)
            fraction = (origin.y - row.minY) / row.height
        } else { fraction = 0 }
        table.rowHeight = codeRowHeight
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: rows.indices))
        updateWidth()
        table.enumerateAvailableRowViews { row, _ in
            for cell in row.subviews {
                (cell as? DiffHunkCell)?.refreshFontSize()
                (cell as? DiffCodeCell)?.refreshFontSize()
            }
        }
        if top != NSNotFound {
            let row = table.rect(ofRow: top)
            origin.y = row.minY + fraction * row.height
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        }
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    package func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return codeRowHeight }
        switch rows[row] {
        case .file: return max(30, codeRowHeight + 6)
        case .hunk: return max(27, codeRowHeight + 4)
        default: return codeRowHeight
        }
    }

    package func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case let .file(section):
            let cell: DiffHunkCell = reuse("file", make: { DiffHunkCell(background: Theme.findBarBg) })
            cell.setLabel(readOnly ? section.path : "\(L10n.text(section.staged ? "Staged" : "Unstaged"))  ·  \(section.path)")
            cell.button.isHidden = true
            cell.selectedButton.isHidden = true
            return cell
        case let .hunk(id, section, hunk):
            let cell: DiffHunkCell = reuse("hunk", make: { DiffHunkCell(background: Theme.gutterBg) })
            let coordinates = "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@"
            cell.setLabel(coordinates + (hunk.heading.map { "  " + $0 } ?? ""))
            cell.button.title = section.staged ? L10n.text("Unstage Hunk") : L10n.text("Stage Hunk")
            cell.button.isEnabled = hunksReady && !busy
            cell.button.isHidden = !section.canApplyHunks
            cell.onClick = { section.apply?(id.hunk, nil) }
            cell.selectedButton.title = section.staged ? L10n.text("Unstage Selected Lines") : L10n.text("Stage Selected Lines")
            cell.selectedButton.isHidden = !section.canApplyHunks
            cell.selectedButton.isEnabled = canApplySelection(id)
            cell.onSelectedClick = { [weak self] in
                guard let self, self.canApplySelection(id), let indices = self.selectedLines[id] else { return }
                section.apply?(id.hunk, indices)
            }
            return cell
        case let .note(text):
            let cell: DiffHunkCell = reuse("note", make: { DiffHunkCell(background: Theme.background) })
            cell.setLabel(text)
            cell.button.isHidden = true
            cell.selectedButton.isHidden = true
            return cell
        case let .split(row, id):
            let cell: DiffCodeCell = reuse("code", make: { DiffCodeCell(frame: .zero) })
            cell.show(row)
            configureSelection(cell, id: id, left: row.left?.lineIndex, right: row.right?.lineIndex)
            return cell
        case let .unified(line, id, index):
            let cell: DiffCodeCell = reuse("code", make: { DiffCodeCell(frame: .zero) })
            cell.show(line)
            configureSelection(cell, id: id, left: index, right: nil)
            return cell
        }
    }

    private func configureSelection(_ cell: DiffCodeCell, id: HunkID?, left: Int?, right: Int?) {
        cell.configureSelection(showGutter: id != nil,
                                left: id == nil ? nil : left, right: id == nil ? nil : right,
                                selected: id.flatMap { selectedLines[$0] } ?? [])
        cell.setSelectionEnabled(hunksReady && !busy, clear: !hunksReady)
        cell.onLineToggle = { [weak self] index, selected in
            if let id { self?.toggleLine(index, in: id, selected: selected) }
        }
    }

    private func reuse<T: NSView>(_ name: String, make: () -> T) -> T {
        let id = NSUserInterfaceItemIdentifier(name)
        let cell = (table.makeView(withIdentifier: id, owner: self) as? T) ?? make()
        cell.identifier = id
        return cell
    }
}

@MainActor
private final class DiffHunkCell: AppearanceBackgroundView {
    let button = NSButton(title: "", target: nil, action: nil)
    let selectedButton = NSButton(title: "", target: nil, action: nil)
    var onClick: (() -> Void)?
    var onSelectedClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    init(background: NSColor) {
        super.init(frame: .zero)
        fillColor = background
        label.textColor = Theme.gutterActiveText
        label.lineBreakMode = .byTruncatingTail
        button.controlSize = .small
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(click)
        selectedButton.controlSize = .small
        selectedButton.bezelStyle = .rounded
        selectedButton.target = self
        selectedButton.action = #selector(clickSelected)
        let stack = NSStackView(views: [button, selectedButton, label])
        stack.spacing = 9
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setLabel(_ text: String) {
        refreshFontSize()
        label.stringValue = text
        label.toolTip = text
    }

    func refreshFontSize() { label.font = Theme.lineNumFont }

    @objc private func click() { onClick?() }
    @objc private func clickSelected() { onSelectedClick?() }
}

@MainActor
private final class DiffCodeCell: NSView {
    private enum Content {
        case split(DiffRow)
        case unified(DiffLine)
    }

    private var content: Content?
    private let leftButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let rightButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var checkboxInset: CGFloat = 0
    var onLineToggle: ((Int, Bool) -> Void)?
    static var gutterScale: CGFloat { max(1, Theme.lineNumFont.pointSize / 11) }
    private let paragraph: NSMutableParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.defaultTabInterval = 28
        style.tabStops = []
        style.lineBreakMode = .byClipping
        return style
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        for button in [leftButton, rightButton] {
            button.controlSize = .small
            button.target = self
            button.action = #selector(selectionChanged(_:))
            button.toolTip = L10n.text("Select this line for staging or unstaging")
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configureSelection(showGutter: Bool, left: Int?, right: Int?, selected: IndexSet) {
        checkboxInset = showGutter ? 22 : 0
        for (button, index) in [(leftButton, left), (rightButton, right)] {
            button.isHidden = index == nil
            if let index {
                button.tag = index
                button.state = selected.contains(index) ? .on : .off
                let lineDescription: String
                switch content {
                case let .split(row):
                    let line = button === leftButton ? row.left : row.right
                    lineDescription = "\(line?.lineNumber ?? 0) \(line?.text ?? "")"
                case let .unified(line):
                    lineDescription = "\(line.newLineNumber ?? line.oldLineNumber ?? 0) \(line.text)"
                case nil: lineDescription = ""
                }
                button.setAccessibilityLabel(L10n.format("Select diff line %@", lineDescription))
            }
        }
        setAccessibilityElement(left == nil && right == nil)
        needsLayout = true
        refreshFontSize()
    }

    func refreshFontSize() {
        paragraph.defaultTabInterval = 28 * Theme.editorFontSize / 13
        needsDisplay = true
    }

    func setSelectionEnabled(_ enabled: Bool, clear: Bool) {
        for button in [leftButton, rightButton] {
            button.isEnabled = enabled
            if clear { button.state = .off }
        }
    }

    override func layout() {
        super.layout()
        let height = min(18, max(0, bounds.height))
        let width = max(0, bounds.width)
        let half = floor(width / 2)
        let leftWidth: CGFloat
        if case .split = content { leftWidth = half } else { leftWidth = width }
        let leftInset = min(4, leftWidth)
        let rightInset = min(4, width - half)
        leftButton.frame = NSRect(x: bounds.minX + leftInset, y: bounds.midY - height / 2,
                                  width: min(16, leftWidth - leftInset), height: height)
        rightButton.frame = NSRect(x: bounds.minX + half + rightInset, y: bounds.midY - height / 2,
                                   width: min(16, width - half - rightInset), height: height)
    }

    @objc private func selectionChanged(_ sender: NSButton) {
        onLineToggle?(sender.tag, sender.state == .on)
    }

    func show(_ row: DiffRow) {
        content = .split(row)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        let parts = [row.left, row.right].compactMap { $0 }.map {
            "\($0.lineNumber.map(String.init) ?? "") \($0.text)"
        }
        setAccessibilityLabel(parts.joined(separator: ", "))
        toolTip = parts.joined(separator: "\n")
        needsDisplay = true
    }

    func show(_ line: DiffLine) {
        content = .unified(line)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(line.newLineNumber ?? line.oldLineNumber ?? 0) \(line.text)")
        toolTip = nil
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let redraw = bounds.intersection(dirtyRect)
        guard !redraw.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        redraw.clip()
        super.draw(dirtyRect)
        switch content {
        case let .split(row):
            let half = floor(bounds.width / 2)
            let left = NSRect(x: bounds.minX, y: bounds.minY, width: half, height: bounds.height)
            let right = NSRect(x: left.maxX, y: bounds.minY, width: bounds.width - half, height: bounds.height)
            drawSide(row.left, in: left)
            drawSide(row.right, in: right)
            if !left.isEmpty, !right.isEmpty {
                Theme.border.setFill()
                NSRect(x: right.minX, y: right.minY, width: min(1, right.width), height: right.height).fill()
            }
        case let .unified(line):
            fill(bounds, kind: line.kind)
            let scale = Self.gutterScale
            drawNumber(line.oldLineNumber, right: bounds.minX + 46 * scale + checkboxInset, bottom: bounds.minY)
            drawNumber(line.newLineNumber, right: bounds.minX + 94 * scale + checkboxInset, bottom: bounds.minY)
            let prefix: String
            switch line.kind {
            case .addition: prefix = "+ "
            case .deletion: prefix = "− "
            case .context, .noNewline: prefix = "  "
            }
            drawText(prefix + line.text, spans: [], kind: line.kind, in: bounds, inset: 101 * scale + checkboxInset)
        case nil:
            break
        }
    }

    private func drawSide(_ cell: DiffCell?, in rect: NSRect) {
        guard !rect.isEmpty else { return }
        guard let cell else {
            Theme.sidebarBg.setFill()
            rect.fill()
            return
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        rect.clip()
        fill(rect, kind: cell.kind)
        let gutter = min(55 * Self.gutterScale + checkboxInset, floor(rect.width * 0.65))
        drawNumber(cell.lineNumber, right: rect.minX + max(0, gutter - 9), bottom: rect.minY)
        drawText(cell.text, spans: cell.changedSpans, kind: cell.kind, in: rect, inset: gutter)
    }

    private func fill(_ rect: NSRect, kind: DiffLineKind) {
        let color: NSColor
        switch kind {
        case .addition: color = DiffViewerViewController.additionLineColor
        case .deletion: color = DiffViewerViewController.deletionLineColor
        case .context, .noNewline: color = Theme.background
        }
        color.setFill()
        rect.fill()
    }

    private func drawNumber(_ number: Int?, right: CGFloat, bottom: CGFloat) {
        guard let number else { return }
        let text = String(number) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.lineNumFont, .foregroundColor: Theme.gutterActiveText]
        text.draw(at: NSPoint(x: right - text.size(withAttributes: attributes).width, y: bottom + 3),
                  withAttributes: attributes)
    }

    private func drawText(_ text: String, spans: [NSRange], kind: DiffLineKind, in rect: NSRect, inset: CGFloat) {
        guard rect.width > inset, rect.height > 2 else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.editorFont, .paragraphStyle: paragraph,
            .foregroundColor: kind == .noNewline ? Theme.gutterActiveText : Theme.foreground,
        ]
        let value = NSMutableAttributedString(string: text, attributes: attributes)
        let color = kind == .deletion ? DiffViewerViewController.deletionWordColor : DiffViewerViewController.additionWordColor
        for span in spans where NSMaxRange(span) <= value.length {
            value.addAttribute(.backgroundColor, value: color, range: span)
        }
        let frame = NSRect(x: rect.minX + inset, y: rect.minY + 2, width: rect.width - inset, height: rect.height - 2)
        NSGraphicsContext.saveGraphicsState()
        frame.clip()
        value.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
    }
}
