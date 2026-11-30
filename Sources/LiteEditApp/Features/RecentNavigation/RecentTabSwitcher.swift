import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

final class RecentTabSwitcher: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    struct Entry {
        let tabID: EditorTabID
        let title: String
        let path: String
        let icon: WorkspaceIconBadge
        let dirty: Bool
    }

    private let entries: [Entry]
    private let table = NSTableView()
    var onCommit: ((EditorTabID) -> Void)?
    var onDismiss: (() -> Void)?

    init(parent: NSWindow, entries: [Entry], surfaceMode: GlassSurfaceMode) {
        self.entries = entries
        let parentContent = parent.contentLayoutRect
        let width = min(420, parentContent.width - 32)
        let height = CGFloat(min(entries.count, 7)) * 38 + 14
        super.init(contentRect: NSRect(x: parent.frame.minX + parentContent.midX - width / 2,
                                       y: parent.frame.minY + parentContent.midY - height / 2,
                                       width: width, height: height),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)

        appearanceSource = parent
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false

        let surface = GlassSurfaceView(material: .popover, blendingMode: .behindWindow, cornerRadius: 13)
        surface.surfaceMode = surfaceMode
        contentView = surface
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = entries.count > 7
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        surface.contentView.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: 7),
            scroll.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor, constant: -7),
            scroll.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor, constant: 5),
            scroll.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor, constant: -5),
        ])

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("RecentTab"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .inset
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = 38
        table.setAccessibilityLabel(L10n.text("Recent Tabs"))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(commit)
        scroll.documentView = table
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        parent.addChildWindow(self, ordered: .above)
        orderFront(nil)
    }

    func cycle(backward: Bool) {
        guard !entries.isEmpty else { return }
        let step = backward ? -1 : 1
        let next = (max(0, table.selectedRow) + step + entries.count) % entries.count
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    @objc func commit() {
        let row = table.selectedRow
        let selected = entries.indices.contains(row) ? entries[row].tabID : nil
        dismiss()
        if let selected { onCommit?(selected) }
    }

    func dismiss() {
        parent?.removeChildWindow(self)
        orderOut(nil)
        onDismiss?()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let id = NSUserInterfaceItemIdentifier("RecentTabCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? QuickOpenResultCell)
            ?? QuickOpenResultCell()
        cell.identifier = id
        cell.update(.init(title: entry.dirty ? "●  " + entry.title : entry.title, detail: entry.path,
                          icon: entry.icon, open: {}))
        cell.setAccessibilityLabel(entry.dirty ? L10n.format("%@, Unsaved", entry.title) : entry.title)
        return cell
    }
}
