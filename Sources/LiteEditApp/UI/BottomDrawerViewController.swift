import AppKit
import LiteEditEditor
import LiteEditLSP

final class BottomDrawerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    struct Diagnostic {
        let location: LSPLocation
        let file: String
        let message: String
        let severity: LSPDiagnosticSeverity?

        var position: String { "\(file):\(UInt(max(0, location.range.start.line)) + 1)" }

        var indicator: (symbol: String, label: String, color: NSColor) {
            switch severity {
            case .error: return ("xmark.circle.fill", "Error", .systemRed)
            case .warning: return ("exclamationmark.triangle.fill", "Warning", .systemOrange)
            case .hint: return ("lightbulb", "Hint", .secondaryLabelColor)
            case .information, nil: return ("info.circle", "Information", .secondaryLabelColor)
            }
        }
    }

    var onNavigate: ((LSPLocation) -> Void)?
    var onClose: (() -> Void)?
    private var diagnostics: [Diagnostic] = []
    private var errors = 0
    private var warnings = 0
    private let table = DiagnosticsTableView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "No workspace diagnostics.")

    override func loadView() {
        view = AppearanceBackgroundView(fillColor: .controlBackgroundColor)
        titleLabel.font = Theme.uiTitleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Utility Drawer") ?? NSImage(),
                             target: self, action: #selector(closeDrawer))
        close.bezelStyle = .inline
        close.toolTip = "Close Utility Drawer (⌘⇧Y)"
        let header = NSStackView(views: [titleLabel, NSView(), close])
        header.spacing = 8

        let separator = NSBox()
        separator.boxType = .separator
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diagnostic"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .plain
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
        table.setAccessibilityLabel("Workspace diagnostics")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        empty.font = Theme.uiFont
        empty.textColor = .secondaryLabelColor
        for child in [separator, header, scroll, empty] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: view.topAnchor),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 23),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 8),
            empty.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            empty.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
        ])
        reload()
    }

    func update(_ diagnostics: [Diagnostic], errors: Int, warnings: Int) {
        self.diagnostics = diagnostics
        self.errors = errors
        self.warnings = warnings
        if isViewLoaded { reload() }
    }

    private func reload() {
        let errorLabel = errors == 1 ? "error" : "errors"
        let warningLabel = warnings == 1 ? "warning" : "warnings"
        titleLabel.stringValue = "Diagnostics (\(errors) \(errorLabel), \(warnings) \(warningLabel))"
        table.reloadData()
        empty.isHidden = !diagnostics.isEmpty
    }

    func numberOfRows(in tableView: NSTableView) -> Int { diagnostics.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let diagnostic = diagnostics[row]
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

    @objc private func closeDrawer() { onClose?() }
    @objc private func openClickedDiagnostic() { openDiagnostic(at: table.clickedRow) }

    private func openDiagnostic(at index: Int) {
        guard diagnostics.indices.contains(index) else { return }
        onNavigate?(diagnostics[index].location)
    }
}

private final class DiagnosticsTableView: NSTableView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }
}
