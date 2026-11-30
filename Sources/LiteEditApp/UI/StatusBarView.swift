import AppKit
import LiteEditCore

final class StatusBarView: AppearanceBackgroundView {
    private let lineColLabel = NSTextField(labelWithString: "Ln 1, Col 1")
    private let langLabel = NSTextField(labelWithString: "Plain Text")
    private let errorCount = NSTextField(labelWithString: "0")
    private let warningCount = NSTextField(labelWithString: "0")
    private let lspLabel = NSTextField(labelWithString: "")
    private let errorIcon = NSImageView()
    private let warningIcon = NSImageView()
    private let diagnostics = NSView()
    let branchButton = NSButton(title: "", target: nil, action: nil)
    let diagnosticsButton = NSButton(title: "", target: nil, action: nil)
    var onShowSourceControl: (() -> Void)?
    var onShowDiagnostics: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fillColor = .windowBackgroundColor
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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
        branchButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branchButton.target = self
        branchButton.action = #selector(showSourceControl)
        branchButton.isHidden = true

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
        let counters = NSStackView(views: [errors, warnings, lspLabel])
        counters.spacing = 7
        counters.translatesAutoresizingMaskIntoConstraints = false
        lspLabel.lineBreakMode = .byTruncatingTail
        lspLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        counters.setVisibilityPriority(.init(300), for: lspLabel)

        let encoding = NSTextField(labelWithString: "UTF-8")
        let indent = NSTextField(labelWithString: "Spaces: 4")
        for label in [lineColLabel, langLabel, encoding, indent, errorCount, warningCount, lspLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
        for label in [errorCount, warningCount, lspLabel] { label.setAccessibilityElement(false) }

        diagnosticsButton.isBordered = false
        diagnosticsButton.target = self
        diagnosticsButton.action = #selector(showDiagnostics)
        diagnosticsButton.translatesAutoresizingMaskIntoConstraints = false
        diagnostics.addSubview(counters)
        diagnostics.addSubview(diagnosticsButton)
        diagnostics.isHidden = true
        diagnosticsButton.isHidden = true

        let encodingGroup = separated(encoding)
        let indentGroup = separated(indent)
        let languageGroup = separated(langLabel)
        let row = NSStackView(views: [
            branchButton, diagnostics, NSView(), languageGroup, encodingGroup, indentGroup, lineColLabel,
        ])
        row.alignment = .centerY
        row.spacing = 8
        row.detachesHiddenViews = true
        row.setVisibilityPriority(.init(800), for: languageGroup)
        row.setVisibilityPriority(.init(600), for: encodingGroup)
        row.setVisibilityPriority(.init(400), for: indentGroup)
        row.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        lineColLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        for child in [row, separator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            branchButton.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            diagnostics.widthAnchor.constraint(lessThanOrEqualToConstant: 205),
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

    private func separated(_ label: NSTextField) -> NSStackView {
        let dot = NSTextField(labelWithString: "·")
        dot.textColor = .tertiaryLabelColor
        dot.setAccessibilityElement(false)
        let group = NSStackView(views: [label, dot])
        group.spacing = 8
        return group
    }

    private func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
    }

    func updateBranch(_ branch: String?) {
        branchButton.title = branch ?? ""
        branchButton.isHidden = branch == nil
        branchButton.toolTip = branch.map { "\($0) · Show Source Control" }
        branchButton.setAccessibilityLabel(branch.map { "Git branch \($0). Show Source Control." })
    }

    func updateCursor(line: Int, col: Int) {
        lineColLabel.stringValue = "Ln \(line), Col \(col)"
    }

    func updateLanguage(_ lang: DocumentLanguage) {
        langLabel.stringValue = lang.displayName
    }

    func updateLanguageServer(_ status: String?, errors: Int, warnings: Int) {
        diagnostics.isHidden = status == nil && errors == 0 && warnings == 0
        diagnosticsButton.isHidden = diagnostics.isHidden
        lspLabel.stringValue = status ?? ""
        lspLabel.isHidden = status == nil
        errorCount.stringValue = String(errors)
        warningCount.stringValue = String(warnings)
        errorIcon.contentTintColor = errors > 0 ? .systemRed : .secondaryLabelColor
        warningIcon.contentTintColor = warnings > 0 ? .systemOrange : .secondaryLabelColor
        let errorLabel = errors == 1 ? "error" : "errors"
        let warningLabel = warnings == 1 ? "warning" : "warnings"
        let counts = "\(errors) \(errorLabel), \(warnings) \(warningLabel). Show diagnostics."
        let description = status.map { "\($0). \(counts)" } ?? counts
        diagnosticsButton.toolTip = description
        diagnosticsButton.setAccessibilityLabel(description)
    }

    @objc private func showSourceControl() { onShowSourceControl?() }
    @objc private func showDiagnostics() { onShowDiagnostics?() }
}
