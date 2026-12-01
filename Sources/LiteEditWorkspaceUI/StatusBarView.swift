import LiteEditPluginAPI
import AppKit
import LiteEditCore

package final class StatusBarView: AppearanceBackgroundView {
    private let lineColLabel = NSTextField(labelWithString: L10n.format("Line: %ld  Col: %ld", 1, 1))
    private let langLabel = NSTextField(labelWithString: L10n.text("Plain Text"))
    private let errorCount = NSTextField(labelWithString: "0")
    private let warningCount = NSTextField(labelWithString: "0")
    private let errorIcon = NSImageView()
    private let warningIcon = NSImageView()
    private let diagnostics = NSView()
    package let branchButton = NSButton(title: "", target: nil, action: nil)
    package let diagnosticsButton = NSButton(title: "", target: nil, action: nil)
    package let languageServerButton = NSButton(title: "", target: nil, action: nil)
    package let drawerButton = ChromeIconButton("rectangle.bottomthird.inset.filled", label: L10n.text("Toggle Utility Drawer (⌘⇧Y)"))
    package var onSwitchGitBranch: (() -> Void)?
    package var onShowDiagnostics: (() -> Void)?
    package var onLanguageServerClick: ((NSButton) -> Void)?
    package var onToggleDrawer: (() -> Void)?

    package override init(frame: NSRect) {
        super.init(frame: frame)
        fillColor = .windowBackgroundColor
        setup()
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        let separator = NSBox()
        separator.boxType = .separator

        branchButton.isBordered = false
        branchButton.bezelStyle = .inline
        branchButton.image = symbol("arrow.triangle.branch")
        branchButton.imagePosition = .imageLeading
        branchButton.font = .systemFont(ofSize: 11)
        branchButton.contentTintColor = .secondaryLabelColor
        branchButton.lineBreakMode = .byTruncatingMiddle
        branchButton.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        branchButton.target = self
        branchButton.action = #selector(switchGitBranch)
        branchButton.isHidden = true

        languageServerButton.isBordered = false
        languageServerButton.bezelStyle = .inline
        languageServerButton.font = .systemFont(ofSize: 11)
        languageServerButton.contentTintColor = .secondaryLabelColor
        languageServerButton.lineBreakMode = .byTruncatingTail
        languageServerButton.setContentCompressionResistancePriority(.init(230), for: .horizontal)
        languageServerButton.target = self
        languageServerButton.action = #selector(showLanguageServerActions(_:))
        languageServerButton.isHidden = true

        errorIcon.image = symbol("xmark.circle.fill")
        warningIcon.image = symbol("exclamationmark.triangle.fill")
        for icon in [errorIcon, warningIcon] {
            icon.setAccessibilityElement(false)
            icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let errors = NSStackView(views: [errorIcon, errorCount])
        let warnings = NSStackView(views: [warningIcon, warningCount])
        errors.spacing = 3
        warnings.spacing = 3
        let counters = NSStackView(views: [errors, warnings])
        counters.spacing = 7
        counters.translatesAutoresizingMaskIntoConstraints = false

        for label in [lineColLabel, langLabel, errorCount, warningCount] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
        for label in [lineColLabel, langLabel] { label.lineBreakMode = .byTruncatingTail }
        for label in [errorCount, warningCount] { label.setAccessibilityElement(false) }

        diagnosticsButton.isBordered = false
        diagnosticsButton.target = self
        diagnosticsButton.action = #selector(showDiagnostics)
        diagnosticsButton.translatesAutoresizingMaskIntoConstraints = false
        diagnostics.addSubview(counters)
        diagnostics.addSubview(diagnosticsButton)
        diagnostics.isHidden = true
        diagnosticsButton.isHidden = true

        drawerButton.target = self
        drawerButton.action = #selector(toggleDrawer)
        let divider = NSBox()
        divider.boxType = .separator
        let row = NSStackView(views: [
            branchButton, diagnostics, languageServerButton, NSView(), langLabel, lineColLabel, divider, drawerButton,
        ])
        row.alignment = .centerY
        row.spacing = 8
        row.detachesHiddenViews = true
        row.setVisibilityPriority(.init(600), for: langLabel)
        row.setVisibilityPriority(.init(300), for: languageServerButton)
        row.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        lineColLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for child in [row, separator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 13),
            drawerButton.widthAnchor.constraint(equalToConstant: 23),
            drawerButton.heightAnchor.constraint(equalToConstant: 22),
            branchButton.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            lineColLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            languageServerButton.widthAnchor.constraint(lessThanOrEqualToConstant: 176),
            languageServerButton.heightAnchor.constraint(equalToConstant: 22),
            counters.leadingAnchor.constraint(equalTo: diagnostics.leadingAnchor, constant: 4),
            counters.trailingAnchor.constraint(equalTo: diagnostics.trailingAnchor, constant: -4),
            counters.centerYAnchor.constraint(equalTo: diagnostics.centerYAnchor),
            diagnostics.heightAnchor.constraint(equalToConstant: 21),
            diagnosticsButton.leadingAnchor.constraint(equalTo: diagnostics.leadingAnchor),
            diagnosticsButton.trailingAnchor.constraint(equalTo: diagnostics.trailingAnchor),
            diagnosticsButton.topAnchor.constraint(equalTo: diagnostics.topAnchor),
            diagnosticsButton.bottomAnchor.constraint(equalTo: diagnostics.bottomAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    private func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
    }

    package func updateBranch(_ branch: String?) {
        branchButton.title = branch ?? ""
        branchButton.isHidden = branch == nil
        branchButton.toolTip = branch.map { L10n.format("%@ · Switch Branch…", $0) }
        branchButton.setAccessibilityLabel(branch.map { L10n.format("Git branch %@. Switch branch.", $0) })
    }

    package func updateCursor(line: Int, col: Int) {
        lineColLabel.stringValue = L10n.format("Line: %ld  Col: %ld", line, col)
        lineColLabel.toolTip = lineColLabel.stringValue
    }

    package func updateMedia(_ label: String) {
        lineColLabel.isHidden = true
        langLabel.stringValue = label
        langLabel.toolTip = label
    }

    package func updateLanguage(_ lang: DocumentLanguage) {
        lineColLabel.isHidden = false
        langLabel.stringValue = L10n.languageName(lang)
        langLabel.toolTip = langLabel.stringValue
    }

    package func updateLanguageServer(_ status: String?, errors: Int, warnings: Int, showsDiagnostics: Bool = true) {
        updateLanguageServerBadge(status)
        diagnostics.isHidden = (!showsDiagnostics || status == nil) && errors == 0 && warnings == 0
        diagnosticsButton.isHidden = diagnostics.isHidden
        errorCount.stringValue = String(errors)
        warningCount.stringValue = String(warnings)
        errorIcon.contentTintColor = errors > 0 ? .systemRed : .secondaryLabelColor
        warningIcon.contentTintColor = warnings > 0 ? .systemOrange : .secondaryLabelColor
        let counts = L10n.format("%@, %@. Show diagnostics.", L10n.errorCount(errors), L10n.warningCount(warnings))
        let description = status.map { "\($0). \(counts)" } ?? counts
        diagnosticsButton.toolTip = description
        diagnosticsButton.setAccessibilityLabel(description)
    }

    package func updateLanguageServerBadge(_ title: String?) {
        guard languageServerButton.title != (title ?? "") || languageServerButton.isHidden != (title == nil) else { return }
        languageServerButton.title = title ?? ""
        languageServerButton.isHidden = title == nil
        languageServerButton.toolTip = title
        languageServerButton.setAccessibilityLabel(title)
    }

    @objc private func switchGitBranch() { onSwitchGitBranch?() }
    @objc private func showDiagnostics() { onShowDiagnostics?() }
    @objc private func showLanguageServerActions(_ sender: NSButton) { onLanguageServerClick?(sender) }
    @objc private func toggleDrawer() { onToggleDrawer?() }

    package func setDrawerVisible(_ visible: Bool) {
        drawerButton.contentTintColor = visible ? .controlAccentColor : .secondaryLabelColor
        let label = visible ? L10n.text("Hide Utility Drawer (⌘⇧Y)") : L10n.text("Show Utility Drawer (⌘⇧Y)")
        drawerButton.toolTip = label
        drawerButton.setAccessibilityLabel(label)
        drawerButton.setAccessibilityValue(visible ? 1 : 0)
    }
}
