import AppKit
import LiteEditEditor
import LiteEditGit

@MainActor
final class SourceControlViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    private enum Row {
        case group(String, Int)
        case file(GitStatusEntry, staged: Bool)
    }

    var onRefresh: (() -> Void)?
    var onAllChanges: (() -> Void)?
    var onStageAll: (() -> Void)?
    var onUnstageAll: (() -> Void)?
    var onFile: ((GitStatusEntry, Bool) -> Void)?
    var onFileAction: ((GitStatusEntry, Bool) -> Void)?
    var onCommit: ((String) -> Void)?
    var onBranches: (() -> Void)?
    var onCheckout: ((String) -> Void)?
    var onCreateBranch: ((String) -> Void)?
    var onHistory: ((Bool) -> Void)?
    var onCommitSelected: ((GitCommit) -> Void)?
    var onBlame: (() -> Void)?

    var historyVisible: Bool { mode.selectedSegment == 1 }

    private let mode = NSSegmentedControl(labels: [L10n.text("Changes"), "History"], trackingMode: .selectOne, target: nil, action: nil)
    private let blame = NSButton(title: "Blame", target: nil, action: nil)
    private let changes = NSView()
    private var graphController: CommitGraphViewController?
    private let branch = NSButton(title: L10n.text("Branch"), target: nil, action: nil)
    private let comparison = NSTextField(labelWithString: "")
    private let refresh = NSButton()
    private let message = NSTextView()
    private let placeholder = NSTextField(labelWithString: L10n.text("Commit message"))
    private let commit = NSButton(title: L10n.text("Commit"), target: nil, action: nil)
    private let stageAll = NSButton(title: L10n.text("Stage All"), target: nil, action: nil)
    private let unstageAll = NSButton(title: L10n.text("Unstage All"), target: nil, action: nil)
    private let allChanges = NSButton(title: L10n.text("All Changes"), target: nil, action: nil)
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private var rows: [Row] = []
    private var status: GitStatus?
    private var busy = false
    private var workspaceHint = L10n.text("Open a folder or a file to use Source Control.")

    override func loadView() {
        let container = NSView()
        view = container
        mode.controlSize = .small
        mode.selectedSegment = 0
        mode.target = self
        mode.action = #selector(modeChanged)
        mode.setAccessibilityLabel(L10n.text("Source Control mode"))
        blame.controlSize = .small
        blame.bezelStyle = .rounded
        blame.target = self
        blame.action = #selector(blameClicked)
        blame.toolTip = L10n.text("Toggle Git Blame (⌘⇧B)")
        blame.setAccessibilityLabel(L10n.text("Toggle Git Blame"))
        let modeBar = NSStackView(views: [mode, NSView(), blame])
        modeBar.spacing = 4
        branch.target = self
        branch.action = #selector(branchesClicked)
        branch.bezelStyle = .rounded
        branch.controlSize = .small
        branch.lineBreakMode = .byTruncatingMiddle
        branch.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        branch.imagePosition = .imageLeading
        branch.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branch.setAccessibilityLabel(L10n.text("Switch or create branch"))

        comparison.font = Theme.uiFontSmall
        comparison.textColor = .secondaryLabelColor
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L10n.text("Refresh Git status"))
        refresh.target = self
        refresh.action = #selector(refreshClicked)
        refresh.bezelStyle = .inline
        refresh.controlSize = .small
        refresh.toolTip = L10n.text("Refresh Git status")
        refresh.setAccessibilityLabel(L10n.text("Refresh Git status"))
        let branchBar = NSStackView(views: [branch, NSView(), comparison, refresh])
        branchBar.spacing = 6

        let commitEditor = NSScrollView()
        commitEditor.borderType = .noBorder
        commitEditor.hasVerticalScroller = true
        commitEditor.autohidesScrollers = true
        commitEditor.drawsBackground = true
        commitEditor.backgroundColor = NSColor.textBackgroundColor
        commitEditor.heightAnchor.constraint(equalToConstant: 57).isActive = true
        message.frame = NSRect(x: 0, y: 0, width: 180, height: 55)
        message.autoresizingMask = [.width]
        message.minSize = .zero
        message.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        message.isVerticallyResizable = true
        message.isHorizontallyResizable = false
        message.textContainer?.widthTracksTextView = true
        message.textContainer?.containerSize = NSSize(width: 180, height: CGFloat.greatestFiniteMagnitude)
        message.isRichText = false
        message.font = Theme.uiFont
        message.textColor = Theme.foreground
        message.backgroundColor = NSColor.textBackgroundColor
        message.insertionPointColor = Theme.foreground
        message.textContainerInset = NSSize(width: 2, height: 4)
        message.delegate = self
        message.isAutomaticQuoteSubstitutionEnabled = false
        message.isAutomaticDashSubstitutionEnabled = false
        message.setAccessibilityLabel(L10n.text("Commit message"))
        commitEditor.documentView = message
        placeholder.font = Theme.uiFont
        placeholder.textColor = Theme.gutterText
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        placeholder.setAccessibilityElement(false)
        message.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: message.leadingAnchor, constant: 7),
            placeholder.topAnchor.constraint(equalTo: message.topAnchor, constant: 4),
        ])

        for (button, action) in [(commit, #selector(commitClicked)), (stageAll, #selector(stageAllClicked)),
                                 (unstageAll, #selector(unstageAllClicked)), (allChanges, #selector(allClicked))] {
            button.target = self
            button.action = action
            button.controlSize = .small
            button.bezelStyle = .rounded
        }
        let commitActions = NSStackView(views: [commit, NSView(), allChanges])
        commitActions.spacing = 4
        let stageActions = NSStackView(views: [stageAll, unstageAll, NSView()])
        stageActions.spacing = 4

        banner.font = Theme.uiFontSmall
        banner.maximumNumberOfLines = 5
        banner.isSelectable = true

        let controls = NSStackView(views: [branchBar, commitEditor, commitActions, stageActions, banner])
        controls.orientation = .vertical
        controls.alignment = .leading
        for child in controls.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: controls.widthAnchor).isActive = true
        }
        controls.spacing = 7

        table.style = .sourceList
        table.backgroundColor = .clear
        table.headerView = nil
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 25
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(fileClicked)
        table.setAccessibilityLabel(L10n.text("Working tree changes"))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        for child in [modeBar, changes] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        for child in [controls, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            changes.addSubview(child)
        }
        NSLayoutConstraint.activate([
            modeBar.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            modeBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            modeBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            changes.topAnchor.constraint(equalTo: modeBar.bottomAnchor, constant: 6),
            changes.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            changes.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            changes.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            controls.topAnchor.constraint(equalTo: changes.topAnchor, constant: 3),
            controls.leadingAnchor.constraint(equalTo: changes.leadingAnchor, constant: 8),
            controls.trailingAnchor.constraint(equalTo: changes.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: changes.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: changes.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: changes.bottomAnchor),
        ])
        updateStatus()
    }

    func reset(hint: String) {
        workspaceHint = hint
        status = nil
        if isViewLoaded {
            updateStatus()
            graphController?.reset(message: hint)
        }
    }

    func show(_ status: GitStatus) {
        self.status = status
        if isViewLoaded { updateStatus() }
    }

    func setBusy(_ busy: Bool) {
        self.busy = busy
        if isViewLoaded {
            updateControls()
            table.enumerateAvailableRowViews { row, _ in
                for cell in row.subviews.compactMap({ $0 as? SourceControlFileCell }) {
                    cell.button.isEnabled = !busy
                }
            }
        }
    }

    func showError(_ error: Error) {
        _ = view
        banner.isHidden = false
        banner.stringValue = LocalizedIssue.message(error)
        banner.toolTip = banner.stringValue
        banner.textColor = .secondaryLabelColor
    }

    func showHistory(_ layout: GitCommitGraphLayout) {
        guard historyVisible else { return }
        graphController?.show(layout)
    }

    func showHistoryMessage(_ text: String) {
        guard historyVisible else { return }
        graphController?.reset(message: text)
    }

    func clearMessage() {
        _ = view
        message.string = ""
        textDidChange(Notification(name: NSText.didChangeNotification, object: message))
    }

    func showBranches(_ branches: [GitBranch]) {
        guard let window = branch.window, window.isVisible else { return }
        let menu = NSMenu()
        for entry in branches {
            let item = NSMenuItem(title: entry.name, action: #selector(checkoutClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.name
            item.state = entry.isCurrent ? .on : .off
            menu.addItem(item)
        }
        if !branches.isEmpty { menu.addItem(.separator()) }
        let create = NSMenuItem(title: L10n.text("Create and Switch Branch…"), action: #selector(createClicked), keyEquivalent: "")
        create.target = self
        menu.addItem(create)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: branch.bounds.minY), in: branch)
    }

    private func updateStatus() {
        let groups: [(String, [GitStatusEntry], Bool)]
        if let status {
            groups = [
                (L10n.text("Merge Conflicts"), status.entries.filter { $0.kind == .unmerged }, false),
                (L10n.text("Staged Changes"), status.entries.filter { $0.kind != .unmerged && $0.isStaged }, true),
                (L10n.text("Changes"), status.entries.filter { $0.kind != .unmerged && $0.isUnstaged }, false),
            ]
            let head = status.branch.isDetached ? L10n.text("Detached HEAD") : (status.branch.head ?? "HEAD")
            branch.title = head
            branch.toolTip = head
            if status.branch.upstream != nil {
                comparison.stringValue = "↑\(status.branch.ahead) ↓\(status.branch.behind)"
                comparison.toolTip = status.branch.upstream
            } else {
                comparison.stringValue = ""
                comparison.toolTip = nil
            }
            banner.stringValue = status.entries.isEmpty ? L10n.text("Working tree clean.") : ""
        } else {
            groups = []
            branch.title = L10n.text("Branch")
            comparison.stringValue = ""
            banner.stringValue = workspaceHint
        }
        banner.textColor = .secondaryLabelColor
        banner.toolTip = banner.stringValue
        banner.isHidden = banner.stringValue.isEmpty
        rows = groups.flatMap { title, entries, staged -> [Row] in
            guard !entries.isEmpty else { return [] }
            return [.group(title, entries.count)] + entries.map { .file($0, staged: staged) }
        }
        table.reloadData()
        updateControls()
    }

    private func updateControls() {
        let hasStatus = status != nil
        let staged = status?.entries.contains { $0.kind != .unmerged && $0.isStaged } == true
        let unstaged = status?.entries.contains { $0.kind == .unmerged || $0.isUnstaged } == true
        branch.isEnabled = hasStatus && !busy
        stageAll.isEnabled = unstaged && !busy
        unstageAll.isEnabled = staged && !busy
        allChanges.isEnabled = hasStatus && !busy
        message.isEditable = hasStatus && !busy
        commit.isEnabled = staged && !busy && !message.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !message.string.isEmpty
        updateControls()
    }

    @objc private func refreshClicked() { onRefresh?() }
    @objc private func allClicked() { onAllChanges?() }
    @objc private func stageAllClicked() { onStageAll?() }
    @objc private func unstageAllClicked() { onUnstageAll?() }
    @objc private func commitClicked() { submitCommit() }
    @objc private func branchesClicked() { onBranches?() }
    @objc private func blameClicked() { onBlame?() }

    @objc private func modeChanged() {
        changes.isHidden = historyVisible
        if historyVisible {
            if graphController == nil {
                let controller = CommitGraphViewController()
                controller.onCommit = { [weak self] commit in self?.onCommitSelected?(commit) }
                graphController = controller
                addChild(controller)
                let graphView = controller.view
                graphView.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(graphView)
                NSLayoutConstraint.activate([
                    graphView.topAnchor.constraint(equalTo: changes.topAnchor),
                    graphView.bottomAnchor.constraint(equalTo: changes.bottomAnchor),
                    graphView.leadingAnchor.constraint(equalTo: changes.leadingAnchor),
                    graphView.trailingAnchor.constraint(equalTo: changes.trailingAnchor),
                ])
            }
            if status == nil { graphController?.reset(message: workspaceHint) }
        }
        graphController?.view.isHidden = !historyVisible
        onHistory?(historyVisible)
    }

    func submitCommit() {
        guard isViewLoaded, commit.isEnabled else {
            view.window?.makeFirstResponder(message)
            return
        }
        onCommit?(message.string)
    }

    @objc private func checkoutClicked(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { onCheckout?(name) }
    }

    @objc private func createClicked() {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("Create and Switch Branch")
        alert.addButton(withTitle: L10n.text("Create"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        input.placeholderString = L10n.text("Branch name")
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { [weak self] response in
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, !name.isEmpty {
                self?.onCreateBranch?(name)
            }
        }
    }

    @objc private func fileClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(row), case let .file(entry, staged) = rows[row] else { return }
        onFile?(entry, staged)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .file = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .group = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case let .group(name, count):
            let label = NSTextField(labelWithString: "\(name)  \(count)")
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
            return label
        case let .file(entry, staged):
            let id = NSUserInterfaceItemIdentifier("changedFile")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SourceControlFileCell)
                ?? SourceControlFileCell()
            cell.identifier = id
            cell.configure(entry, staged: staged, busy: busy)
            cell.onClick = { [weak self] in self?.onFileAction?(entry, staged) }
            return cell
        }
    }
}

@MainActor
private final class SourceControlFileCell: NSView {
    let button = NSButton()
    var onClick: (() -> Void)?
    private let badge = NSTextField(labelWithString: "")
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        badge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        badge.alignment = .center
        badge.widthAnchor.constraint(equalToConstant: 14).isActive = true
        label.font = Theme.uiFont
        label.textColor = Theme.sidebarText
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.controlSize = .small
        button.bezelStyle = .inline
        button.target = self
        button.action = #selector(click)
        let stack = NSStackView(views: [badge, label, NSView(), button])
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ entry: GitStatusEntry, staged: Bool, busy: Bool) {
        let code: Character
        switch entry.kind {
        case .unmerged: code = "U"
        case .untracked: code = "?"
        default: code = staged ? entry.indexStatus : entry.worktreeStatus
        }
        badge.stringValue = String(code)
        switch code {
        case "A": badge.textColor = .systemGreen
        case "D", "U": badge.textColor = .systemRed
        case "R", "C": badge.textColor = .systemPurple
        case "?": badge.textColor = .secondaryLabelColor
        default: badge.textColor = .systemOrange
        }
        label.stringValue = entry.path
        label.toolTip = entry.originalPath.map { "\($0) → \(entry.path)" } ?? entry.path
        button.image = NSImage(systemSymbolName: staged ? "minus" : "plus", accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.toolTip = L10n.format(staged ? "Unstage %@" : "Stage %@", entry.path)
        button.setAccessibilityLabel(button.toolTip)
        button.isEnabled = !busy
    }

    @objc private func click() { onClick?() }
}
