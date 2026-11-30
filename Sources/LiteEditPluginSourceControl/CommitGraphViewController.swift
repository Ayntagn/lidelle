import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor
import LiteEditGit

@MainActor
package final class CommitGraphViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    package var onCommit: ((GitCommit) -> Void)?
    var canReviewCommit: () -> Bool = { false }
    var onReviewCommit: ((GitCommit, NSView) -> Void)?
    private let table = CommitGraphTable()
    private let scroll = NSScrollView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("commit"))
    private let message = NSTextField(wrappingLabelWithString: "Loading commit history…")
    private var graph = GitCommitGraphLayout(commits: [])

    package override func loadView() {
        let container = NSView()
        view = container

        table.style = .inset
        table.backgroundColor = .clear
        table.headerView = nil
        table.rowHeight = 38
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(commitClicked)
        table.contextMenu = { [weak self] row in
            guard let self, self.canReviewCommit(), let commit = self.graphRow(at: row)?.commit else { return nil }
            let menu = NSMenu()
            menu.addItem(WorkspaceMenuItem(title: L10n.text("Review Commit")) { [weak self] in
                guard let self else { return }
                self.onReviewCommit?(commit, self.table)
            })
            return menu
        }
        table.setAccessibilityLabel("Commit graph")
        column.resizingMask = .autoresizingMask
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
        message.font = Theme.uiFontSmall
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 5
        message.isSelectable = true

        for child in [scroll, message] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            message.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            message.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            message.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
        ])
    }

    package func show(_ graph: GitCommitGraphLayout) {
        _ = view
        let selected = graphRow(at: table.selectedRow)?.commit.hash
        self.graph = graph
        column.minWidth = graphWidth + 126
        table.reloadData()
        if let selected, let row = graph.nodes.firstIndex(where: { $0.commit.hash == selected }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        message.stringValue = "No commits yet."
        message.isHidden = !graph.nodes.isEmpty
    }

    package func reset(message text: String) {
        show(GitCommitGraphLayout(commits: []))
        message.stringValue = text
    }

    private var graphWidth: CGFloat { 13 + CGFloat(max(graph.laneCount, 1)) * 12 }

    private func graphRow(at index: Int) -> GitCommitGraphLayout.Node? {
        graph.nodes.indices.contains(index) ? graph.nodes[index] : nil
    }

    @objc private func commitClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        if let node = graphRow(at: row) { onCommit?(node.commit) }
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { graph.nodes.count }

    package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let node = graphRow(at: row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("commit")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? CommitGraphCell) ?? CommitGraphCell(frame: .zero)
        cell.identifier = id
        cell.show(node, graphWidth: graphWidth)
        return cell
    }
}

private final class CommitGraphTable: NSTableView {
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil))) ?? super.menu(for: event)
    }
}

@MainActor
private final class CommitGraphCell: NSView {
    private static let palette: [NSColor] = [.systemTeal, .systemOrange, .systemPurple, .systemGreen,
                                             .systemPink, .systemBlue, .systemYellow]
    private static let dateFormatter = DateFormatter()
    private let subject = NSTextField(labelWithString: "")
    private let details = NSTextField(labelWithString: "")
    private let refs = NSTextField(labelWithString: "")
    private var node: GitCommitGraphLayout.Node?
    private var graphWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        subject.font = .systemFont(ofSize: 12, weight: .medium)
        subject.textColor = .labelColor
        details.font = Theme.uiFontSmall
        details.textColor = .secondaryLabelColor
        refs.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        refs.textColor = .secondaryLabelColor
        for field in [subject, details, refs] {
            field.lineBreakMode = .byTruncatingTail
            field.setAccessibilityElement(false)
            addSubview(field)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ node: GitCommitGraphLayout.Node, graphWidth: CGFloat) {
        self.node = node
        self.graphWidth = graphWidth
        let commit = node.commit
        let date = Self.dateFormatter
        date.dateStyle = .medium
        date.timeStyle = .none
        let displayDate = date.string(from: commit.timestamp)
        let decorations = commit.refs.joined(separator: " · ")
        subject.stringValue = commit.subject.isEmpty ? "(No commit message)" : commit.subject
        details.stringValue = "\(commit.shortHash)  ·  \(commit.author)"
        refs.isHidden = decorations.isEmpty
        refs.stringValue = decorations
        toolTip = "\(subject.stringValue)\n\(commit.shortHash) · \(commit.author) · \(displayDate)" +
            (decorations.isEmpty ? "" : "\n\(decorations)")
        setAccessibilityLabel(toolTip)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let textWidth = max(0, bounds.width - graphWidth - 8)
        let badgeWidth = refs.isHidden ? 0 : min(refs.intrinsicContentSize.width + 5, textWidth * 0.55)
        let detailWidth = max(0, textWidth - badgeWidth - (badgeWidth > 0 ? 4 : 0))
        subject.frame = NSRect(x: graphWidth, y: bounds.midY + 1, width: textWidth, height: 16)
        refs.frame = NSRect(x: graphWidth, y: bounds.midY - 14, width: badgeWidth, height: 13)
        details.frame = NSRect(x: graphWidth + textWidth - detailWidth, y: bounds.midY - 15, width: detailWidth, height: 14)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let node else { return }
        func x(_ lane: Int) -> CGFloat { 12 + CGFloat(lane) * 12 }
        func color(_ index: Int) -> NSColor { Self.palette[index % Self.palette.count] }
        func draw(_ segments: [GitCommitGraphLayout.Segment], from start: CGFloat, to end: CGFloat) {
            for segment in segments {
                let path = NSBezierPath()
                path.lineWidth = 1.6
                let startX = x(segment.startLane)
                let endX = x(segment.endLane)
                path.move(to: NSPoint(x: startX, y: start))
                path.curve(to: NSPoint(x: endX, y: end),
                           controlPoint1: NSPoint(x: startX, y: (start + end) / 2),
                           controlPoint2: NSPoint(x: endX, y: (start + end) / 2))
                color(segment.colorIndex).setStroke()
                path.stroke()
            }
        }
        draw(node.incoming, from: bounds.maxY, to: bounds.midY)
        draw(node.outgoing, from: bounds.midY, to: bounds.minY)
        color(node.colorIndex).setFill()
        NSBezierPath(ovalIn: NSRect(x: x(node.lane) - 3, y: bounds.midY - 3, width: 6, height: 6)).fill()
    }
}
