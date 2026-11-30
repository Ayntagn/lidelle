import AppKit
import LiteEditCore
import LiteEditEditor

final class StatusBarView: AppearanceBackgroundView {
    private let lineColLabel = NSTextField(labelWithString: "Ln 1, Col 1")
    private let langLabel    = NSTextField(labelWithString: "Plain Text")
    private let encLabel     = NSTextField(labelWithString: "UTF-8")
    private let indentLabel  = NSTextField(labelWithString: "Spaces: 4")
    private let languageServerButton = NSButton(title: "", target: nil, action: nil)
    var onShowDiagnostics: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fillColor = Theme.statusBg
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        for label in [lineColLabel, langLabel, encLabel, indentLabel] {
            label.font = Theme.uiFontSmall
            label.textColor = Theme.statusText
        }
        languageServerButton.isBordered = false
        languageServerButton.font = Theme.uiFontSmall
        languageServerButton.target = self
        languageServerButton.action = #selector(showDiagnostics)
        languageServerButton.isHidden = true

        let row = NSStackView(views: [lineColLabel, indentLabel, NSView(), languageServerButton, encLabel, langLabel])
        row.spacing = 10
        row.detachesHiddenViews = true
        row.setVisibilityPriority(.mustHold, for: lineColLabel)
        row.setVisibilityPriority(.mustHold, for: languageServerButton)
        row.setVisibilityPriority(.init(800), for: langLabel)
        row.setVisibilityPriority(.init(500), for: encLabel)
        row.setVisibilityPriority(.init(100), for: indentLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func updateCursor(line: Int, col: Int) {
        lineColLabel.stringValue = "Ln \(line), Col \(col)"
    }

    func updateLanguage(_ lang: DocumentLanguage) {
        langLabel.stringValue = lang.displayName
    }

    func updateLanguageServer(_ status: String?, errors: Int, warnings: Int) {
        languageServerButton.isHidden = status == nil
        guard let status else { return }
        let title = "\(status)  ·  \(errors)E \(warnings)W"
        languageServerButton.attributedTitle = NSAttributedString(
            string: title, attributes: [.font: Theme.uiFontSmall, .foregroundColor: Theme.statusText])
        let description = "\(status), \(errors) errors, \(warnings) warnings. Show diagnostics."
        languageServerButton.toolTip = description
        languageServerButton.setAccessibilityLabel(description)
    }

    @objc private func showDiagnostics() {
        onShowDiagnostics?()
    }
}
