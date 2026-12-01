import LiteEditCore
import LiteEditPluginAPI
import AppKit
import LiteEditEditor

package final class BottomDrawerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Section: Int { case diagnostics, output }

    fileprivate struct Activity {
        let date = Date()
        let message: String
    }

    package struct ActivityLog {
        fileprivate var entries: [Activity] = []
        package var messages: [String] { entries.map(\.message) }

        package init() {}

        @discardableResult
        package mutating func append(_ message: String) -> Bool {
            guard entries.first?.message != message else { return false }
            entries.insert(Activity(message: message), at: 0)
            if entries.count > 100 { entries.removeLast() }
            return true
        }
    }

    package struct Diagnostic {
        package let location: DocumentLocation
        package let file: String
        package let message: String
        package let severity: DiagnosticSeverity?

        package init(location: DocumentLocation, file: String, message: String, severity: DiagnosticSeverity?) {
            self.location = location
            self.file = file
            self.message = message
            self.severity = severity
        }

        package var position: String { "\(file):\(UInt(max(0, location.range.start.line)) + 1)" }

        package var indicator: (symbol: String, label: String, color: NSColor) {
            switch severity {
            case .error: return ("xmark.circle.fill", L10n.text("Error"), .systemRed)
            case .warning: return ("exclamationmark.triangle.fill", L10n.text("Warning"), .systemOrange)
            case .hint: return ("lightbulb", L10n.text("Hint"), .secondaryLabelColor)
            case .information, nil: return ("info.circle", L10n.text("Information"), .secondaryLabelColor)
            }
        }
    }

    package var onNavigate: ((DocumentLocation) -> Void)?
    package typealias DiagnosticMenu = (Diagnostic, NSView) -> NSMenu?
    package var diagnosticMenu: DiagnosticMenu?
    package var onClose: (() -> Void)?
    private var diagnostics: [Diagnostic] = []
    private var visibleDiagnostics: [Diagnostic] = []
    private var activity = ActivityLog()
    package var activityMessages: [String] { activity.messages }
    private var visibleActivity: [Activity] = []
    private var section = Section.diagnostics
    private var errors = 0
    private var warnings = 0
    private let table = DiagnosticsTableView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "")
    private let filter = NSSearchField()
    private let rail = IconSwitcher(items: [
        .init(title: L10n.text("Diagnostics"), symbol: "ladybug", selectedSymbol: "exclamationmark.triangle"),
        .init(title: L10n.text("Output"), symbol: "list.bullet.rectangle", selectedSymbol: "list.bullet.rectangle.fill"),
    ], label: L10n.text("Utility Drawer"), vertical: true)

    package override func loadView() {
        view = NSView()
        titleLabel.font = Theme.uiTitleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rail.onSelect = { [weak self] index in
            guard let section = Section(rawValue: index) else { return }
            self?.show(section)
        }
        rail.select(section.rawValue)

        let railDivider = NSBox()
        railDivider.boxType = .separator
        let footerDivider = NSBox()
        footerDivider.boxType = .separator
        filter.placeholderString = L10n.text("Filter")
        filter.setAccessibilityLabel(L10n.text("Filter utility results"))
        filter.controlSize = .small
        filter.font = Theme.uiFontSmall
        filter.delegate = self
        filter.target = self
        filter.action = #selector(filterChanged)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diagnostic"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .inset
        table.rowHeight = 23
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openClickedDiagnostic)
        table.onReturn = { [weak self] in
            guard let self else { return }
            self.openDiagnostic(at: self.table.selectedRow)
        }
        table.contextMenu = { [weak self] row in self?.contextMenu(for: row) }
        table.setAccessibilityLabel(L10n.text("Workspace diagnostics"))

        let scroll = NSScrollView()
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        empty.font = Theme.uiFont
        empty.textColor = .secondaryLabelColor
        for child in [rail, railDivider, titleLabel, scroll, empty, footerDivider, filter] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
            rail.topAnchor.constraint(equalTo: view.topAnchor, constant: 2),
            railDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 31),
            railDivider.widthAnchor.constraint(equalToConstant: 1),
            railDivider.topAnchor.constraint(equalTo: view.topAnchor),
            railDivider.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            titleLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: railDivider.trailingAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: railDivider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 4),
            empty.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            empty.trailingAnchor.constraint(lessThanOrEqualTo: titleLabel.trailingAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -24),
            filter.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 7),
            filter.centerYAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            filter.widthAnchor.constraint(equalToConstant: 130),
        ])
        reload()
    }

    package func update(_ diagnostics: [Diagnostic], errors: Int, warnings: Int) {
        self.diagnostics = diagnostics
        self.errors = errors
        self.warnings = warnings
        if isViewLoaded, section == .diagnostics { reload() }
    }

    package func showDiagnostics() { show(.diagnostics) }

    package func showOutput() { show(.output) }

    package func focusResults() {
        guard isViewLoaded, !view.isHiddenOrHasHiddenAncestor else { return }
        view.window?.makeFirstResponder(table)
    }

    package func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              isViewLoaded, !view.isHiddenOrHasHiddenAncestor, let window = view.window, event.window === window,
              window.attachedSheet == nil,
              let focused = FieldEditorFocus.control(in: window), focused.isDescendant(of: view),
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if event.keyCode == 53, let onClose {
            onClose()
            return true
        }
        let switcherFocused = focused.isDescendant(of: rail)
        guard focused === table || switcherFocused else { return false }
        switch (event.keyCode, switcherFocused) {
        case (123, _), (126, true): show(.diagnostics, moveSwitcherFocus: switcherFocused)
        case (124, _), (125, true): show(.output, moveSwitcherFocus: switcherFocused)
        default: return false
        }
        return true
    }

    package func restoreActivity(_ log: ActivityLog) {
        activity = log
        if isViewLoaded, section == .output { reload() }
    }

    package func log(_ message: String) {
        guard activity.append(message) else { return }
        if isViewLoaded, section == .output { reload() }
    }

    package func clearActivityLog() {
        activity = ActivityLog()
        if isViewLoaded, section == .output { reload() }
    }

    private func show(_ section: Section, moveSwitcherFocus: Bool = false) {
        let changed = section != self.section
        if changed {
            self.section = section
            filter.stringValue = ""
        }
        guard isViewLoaded else { return }
        rail.select(section.rawValue, moveFocus: moveSwitcherFocus)
        if changed { reload() }
    }

    private func contextMenu(for row: Int) -> NSMenu? {
        switch section {
        case .diagnostics:
            guard visibleDiagnostics.indices.contains(row) else { return nil }
            return diagnosticMenu?(visibleDiagnostics[row], table)
        case .output:
            let menu = NSMenu()
            menu.autoenablesItems = false
            let clear = WorkspaceMenuItem(title: L10n.text("Clear Activity Log")) { [weak self] in self?.clearActivityLog() }
            clear.isEnabled = !activity.entries.isEmpty
            menu.addItem(clear)
            return menu
        }
    }

    private func reload() {
        let query = filter.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch section {
        case .diagnostics:
            titleLabel.stringValue = L10n.format("Diagnostics (%@, %@)", L10n.errorCount(errors), L10n.warningCount(warnings))
            visibleDiagnostics = diagnostics.filter {
                query.isEmpty || $0.message.localizedCaseInsensitiveContains(query) || $0.position.localizedCaseInsensitiveContains(query)
            }
            empty.stringValue = query.isEmpty ? L10n.text("No workspace diagnostics.") : L10n.text("No matching diagnostics.")
            empty.isHidden = !visibleDiagnostics.isEmpty
        case .output:
            titleLabel.stringValue = L10n.text("Output")
            visibleActivity = activity.entries.filter { query.isEmpty || $0.message.localizedCaseInsensitiveContains(query) }
            empty.stringValue = query.isEmpty ? L10n.text("No recent activity.") : L10n.text("No matching events.")
            empty.isHidden = !visibleActivity.isEmpty
        }
        table.setAccessibilityLabel(titleLabel.stringValue)
        table.reloadData()
    }

    package func controlTextDidChange(_ notification: Notification) { reload() }
    @objc private func filterChanged() { reload() }

    package func numberOfRows(in tableView: NSTableView) -> Int {
        section == .diagnostics ? visibleDiagnostics.count : visibleActivity.count
    }

    package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if section == .output {
            let event = visibleActivity[row]
            let time = NSTextField(labelWithString: event.date.formatted(date: .omitted, time: .standard))
            time.font = Theme.lineNumFont
            time.textColor = .secondaryLabelColor
            let message = NSTextField(labelWithString: event.message)
            message.font = Theme.uiFont
            message.lineBreakMode = .byTruncatingTail
            message.toolTip = event.message
            let row = NSStackView(views: [time, message, NSView()])
            row.spacing = 8
            return row
        }
        let diagnostic = visibleDiagnostics[row]
        let indicator = diagnostic.indicator
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: indicator.symbol, accessibilityDescription: indicator.label)
        icon.contentTintColor = indicator.color
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let message = NSTextField(labelWithString: diagnostic.message)
        message.font = Theme.uiFont
        message.lineBreakMode = .byTruncatingTail
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let file = NSTextField(labelWithString: diagnostic.position)
        file.font = Theme.uiFontSmall
        file.textColor = .secondaryLabelColor
        file.lineBreakMode = .byTruncatingHead
        file.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        let row = NSStackView(views: [icon, message, NSView(), file])
        row.spacing = 8
        row.toolTip = "\(indicator.label) · \(diagnostic.position)\n\(diagnostic.message)"
        return row
    }

    @objc private func openClickedDiagnostic() { openDiagnostic(at: table.clickedRow) }

    private func openDiagnostic(at index: Int) {
        guard section == .diagnostics, visibleDiagnostics.indices.contains(index) else { return }
        onNavigate?(visibleDiagnostics[index].location)
    }
}

private final class DiagnosticsTableView: NSTableView {
    var onReturn: (() -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil))) ?? super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }
}
