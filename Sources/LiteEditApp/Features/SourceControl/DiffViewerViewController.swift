import AppKit
import LiteEditEditor
import LiteEditGit

struct DiffSection: Sendable {
    let file: GitFileDiff
    let staged: Bool
    let canApplyHunks: Bool

    var path: String { file.newPath ?? file.oldPath ?? "File" }
}

@MainActor
final class DiffViewerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row: Sendable {
        case file(DiffSection)
        case hunk(DiffSection, GitDiffHunk)
        case split(GitDiffRow)
        case unified(GitDiffLine)
        case note(String)

        static func build(sections: [DiffSection], sideBySide: Bool) throws -> (rows: [Row], longestLine: Int) {
            var rows: [Row] = []
            var longestLine = 0
            for section in sections {
                try Task.checkCancellation()
                rows.append(.file(section))
                if section.file.hunks.isEmpty {
                    rows.append(.note(section.file.isBinary ? "Binary file" : "File metadata changed"))
                }
                for hunk in section.file.hunks {
                    try Task.checkCancellation()
                    rows.append(.hunk(section, hunk))
                    for line in hunk.lines {
                        longestLine = max(longestLine, line.text.utf16.count)
                    }
                    if sideBySide {
                        rows.append(contentsOf: hunk.sideBySideRows.map(Row.split))
                    } else {
                        rows.append(contentsOf: hunk.lines.map(Row.unified))
                    }
                }
            }
            return (rows, longestLine)
        }
    }

    var onClose: (() -> Void)?
    var onHunkAction: ((DiffSection, GitDiffHunk) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let scopeLabel = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let layoutControl = NSSegmentedControl(labels: ["Side-by-Side", "Unified"], trackingMode: .selectOne,
                                                   target: nil, action: nil)
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
    private let scroll = NSScrollView()
    private var rows: [Row] = []
    private var sections: [DiffSection] = []
    private var renderTask: Task<Void, Never>?
    private var requiredWidth: CGFloat = 0
    private var busy = false
    private var hunksReady = false

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = Theme.background.cgColor
        container.appearance = NSAppearance(named: .darkAqua)
        view = container

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.foreground
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.font = Theme.uiFontSmall
        scopeLabel.textColor = Theme.gutterActiveText
        layoutControl.controlSize = .small
        layoutControl.selectedSegment = 0
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        layoutControl.setAccessibilityLabel("Diff layout")
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Diff") ?? NSImage(),
                             target: self, action: #selector(closeDiff))
        close.bezelStyle = .inline
        close.toolTip = "Close Diff (⌘W)"
        close.setAccessibilityLabel("Close Diff")

        let header = NSStackView(views: [titleLabel, NSView(), scopeLabel, layoutControl, close])
        header.spacing = 10
        message.font = Theme.uiFont
        message.textColor = Theme.gutterActiveText
        message.maximumNumberOfLines = 3

        table.dataSource = self
        table.delegate = self
        table.rowHeight = 21
        table.intercellSpacing = .zero
        table.headerView = nil
        table.backgroundColor = Theme.background
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel("File changes")
        column.maxWidth = CGFloat.greatestFiniteMagnitude
        table.addTableColumn(column)

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateWidth),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)

        for child in [header, message, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        let body = NSStackView(views: [message, scroll])
        body.orientation = .vertical
        body.alignment = .width
        body.spacing = 0
        body.detachesHiddenViews = true
        body.setVisibilityPriority(.mustHold, for: scroll)
        for child in [header, body] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 7),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        message.isHidden = true
    }

    func setSelection(title: String, scope: String) {
        _ = view
        titleLabel.stringValue = title
        titleLabel.toolTip = title
        scopeLabel.stringValue = scope
        sections = []
        beginReload()
        rows = []
        table.reloadData()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        setMessage("Loading diff…")
    }

    func show(sections: [DiffSection]) {
        self.sections = sections
        setMessage(sections.isEmpty ? "No changes in this diff." : nil)
        render()
    }

    func showError(_ error: Error) {
        if isViewLoaded { setMessage(error.localizedDescription, error: true) }
    }

    func setBusy(_ busy: Bool) {
        guard self.busy != busy else { return }
        self.busy = busy
        updateHunkControls()
    }

    func beginReload() {
        cancelRender()
        hunksReady = false
        updateHunkControls()
    }

    private func updateHunkControls() {
        guard isViewLoaded else { return }
        table.enumerateAvailableRowViews { row, _ in
            for cell in row.subviews.compactMap({ $0 as? DiffHunkCell }) {
                cell.button.isEnabled = self.hunksReady && !self.busy
            }
        }
    }

    func cancelRender() {
        renderTask?.cancel()
        renderTask = nil
    }

    private func setMessage(_ text: String?, error: Bool = false) {
        message.stringValue = text.map { "   " + $0 } ?? ""
        message.textColor = error ? .systemOrange : Theme.gutterActiveText
        message.isHidden = text == nil
    }

    @objc private func closeDiff() { onClose?() }
    @objc private func layoutChanged() {
        if hunksReady { render() }
    }

    private func render() {
        cancelRender()
        let sections = self.sections
        let sideBySide = layoutControl.selectedSegment == 0
        let builder = Task.detached(priority: .userInitiated) {
            try Row.build(sections: sections, sideBySide: sideBySide)
        }
        renderTask = Task { [weak self] in
            await withTaskCancellationHandler {
                guard let result = try? await builder.value, !Task.isCancelled, let self else { return }
                self.rows = result.rows
                self.hunksReady = true
                self.requiredWidth = sideBySide ? 0 : CGFloat(result.longestLine) * 8 + 112
                self.scroll.hasHorizontalScroller = !sideBySide
                self.updateWidth()
                self.table.reloadData()
                // The user can switch layouts while the first render is in progress.
                if sideBySide != (self.layoutControl.selectedSegment == 0) { self.render() }
            } onCancel: {
                builder.cancel()
            }
        }
    }

    @objc private func updateWidth() {
        let width = max(scroll.contentView.bounds.width, requiredWidth)
        if abs(column.width - width) >= 1 { column.width = width }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 21 }
        switch rows[row] {
        case .file: return 30
        case .hunk: return 27
        default: return 21
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case let .file(section):
            let cell: DiffHunkCell = reuse("file", make: { DiffHunkCell(background: Theme.findBarBg) })
            cell.setLabel("\(section.staged ? "Staged" : "Unstaged")  ·  \(section.path)")
            cell.button.isHidden = true
            return cell
        case let .hunk(section, hunk):
            let cell: DiffHunkCell = reuse("hunk", make: { DiffHunkCell(background: Theme.gutterBg) })
            let coordinates = "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@"
            cell.setLabel(coordinates + (hunk.heading.map { "  " + $0 } ?? ""))
            cell.button.title = section.staged ? "Unstage Hunk" : "Stage Hunk"
            cell.button.isEnabled = hunksReady && !busy
            cell.button.isHidden = !section.canApplyHunks
            cell.onClick = { [weak self] in self?.onHunkAction?(section, hunk) }
            return cell
        case let .note(text):
            let cell: DiffHunkCell = reuse("note", make: { DiffHunkCell(background: Theme.background) })
            cell.setLabel(text)
            cell.button.isHidden = true
            return cell
        case let .split(row):
            let cell: DiffCodeCell = reuse("code", make: { DiffCodeCell() })
            cell.show(row)
            return cell
        case let .unified(line):
            let cell: DiffCodeCell = reuse("code", make: { DiffCodeCell() })
            cell.show(line)
            return cell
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
private final class DiffHunkCell: NSView {
    let button = NSButton(title: "", target: nil, action: nil)
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    init(background: NSColor) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = background.cgColor
        label.font = Theme.lineNumFont
        label.textColor = Theme.gutterActiveText
        label.lineBreakMode = .byTruncatingTail
        button.controlSize = .small
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(click)
        let stack = NSStackView(views: [button, label])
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
        label.stringValue = text
        label.toolTip = text
    }

    @objc private func click() { onClick?() }
}

@MainActor
private final class DiffCodeCell: NSView {
    private enum Content {
        case split(GitDiffRow)
        case unified(GitDiffLine)
    }

    private var content: Content?
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.defaultTabInterval = 28
        style.tabStops = []
        style.lineBreakMode = .byClipping
        return style
    }()

    func show(_ row: GitDiffRow) {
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

    func show(_ line: GitDiffLine) {
        content = .unified(line)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(line.newLineNumber ?? line.oldLineNumber ?? 0) \(line.text)")
        toolTip = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        switch content {
        case let .split(row):
            let half = (bounds.width / 2).rounded(.down)
            let left = NSRect(x: 0, y: 0, width: half, height: bounds.height)
            let right = NSRect(x: half, y: 0, width: bounds.width - half, height: bounds.height)
            drawSide(row.left, in: left)
            drawSide(row.right, in: right)
            Theme.border.setFill()
            NSRect(x: half, y: 0, width: 1, height: bounds.height).fill()
        case let .unified(line):
            fill(bounds, kind: line.kind)
            drawNumber(line.oldLineNumber, x: 0)
            drawNumber(line.newLineNumber, x: 48)
            let prefix: String
            switch line.kind {
            case .addition: prefix = "+ "
            case .deletion: prefix = "− "
            case .context, .noNewline: prefix = "  "
            }
            drawText(prefix + line.text, spans: [], kind: line.kind, in: bounds, inset: 101)
        case nil:
            break
        }
    }

    private func drawSide(_ cell: GitDiffCell?, in rect: NSRect) {
        guard let cell else {
            Theme.sidebarBg.setFill()
            rect.fill()
            return
        }
        fill(rect, kind: cell.kind)
        drawNumber(cell.lineNumber, x: rect.minX)
        drawText(cell.text, spans: cell.changedSpans, kind: cell.kind, in: rect, inset: 55)
    }

    private func fill(_ rect: NSRect, kind: GitDiffLineKind) {
        let color: NSColor
        switch kind {
        case .addition: color = .systemGreen.withAlphaComponent(0.14)
        case .deletion: color = .systemRed.withAlphaComponent(0.16)
        case .context, .noNewline: color = Theme.background
        }
        color.setFill()
        rect.fill()
    }

    private func drawNumber(_ number: Int?, x: CGFloat) {
        guard let number else { return }
        let text = String(number) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.lineNumFont, .foregroundColor: Theme.gutterActiveText]
        text.draw(at: NSPoint(x: x + 46 - text.size(withAttributes: attributes).width, y: 3), withAttributes: attributes)
    }

    private func drawText(_ text: String, spans: [NSRange], kind: GitDiffLineKind, in rect: NSRect, inset: CGFloat) {
        guard rect.width > inset else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: paragraph,
            .foregroundColor: kind == .noNewline ? Theme.gutterActiveText : Theme.foreground,
        ]
        let value = NSMutableAttributedString(string: text, attributes: attributes)
        let color = (kind == .deletion ? NSColor.systemRed : .systemGreen).withAlphaComponent(0.40)
        for span in spans where NSMaxRange(span) <= value.length {
            value.addAttribute(.backgroundColor, value: color, range: span)
        }
        let frame = NSRect(x: rect.minX + inset, y: 2, width: rect.width - inset, height: rect.height - 2)
        NSGraphicsContext.saveGraphicsState()
        frame.clip()
        value.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
    }
}
