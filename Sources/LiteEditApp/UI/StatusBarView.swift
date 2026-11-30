import AppKit
import LiteEditCore
import LiteEditEditor

final class StatusBarView: NSView {
    private let lineColLabel = NSTextField(labelWithString: "Ln 1, Col 1")
    private let langLabel    = NSTextField(labelWithString: "Plain Text")
    private let encLabel     = NSTextField(labelWithString: "UTF-8")
    private let indentLabel  = NSTextField(labelWithString: "Spaces: 4")
    private let languageServerButton = NSButton(title: "", target: nil, action: nil)
    var onShowDiagnostics: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.statusBg.cgColor
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        let midY = (h - 16) / 2
        lineColLabel.frame = NSRect(x: 14, y: midY, width: 100, height: 16)
        indentLabel.frame = NSRect(x: 120, y: midY, width: 80, height: 16)
        langLabel.sizeToFit()
        langLabel.frame.origin = NSPoint(x: bounds.width - 14 - langLabel.frame.width, y: midY)
        encLabel.sizeToFit()
        encLabel.frame.origin = NSPoint(x: langLabel.frame.minX - 20 - encLabel.frame.width, y: midY)
        languageServerButton.sizeToFit()
        languageServerButton.frame.origin = NSPoint(
            x: encLabel.frame.minX - 12 - languageServerButton.frame.width,
            y: (h - languageServerButton.frame.height) / 2)
    }

    private func setup() {
        let labels = [lineColLabel, langLabel, encLabel, indentLabel]
        for l in labels {
            l.font = Theme.uiFontSmall
            l.textColor = Theme.statusText
            l.isBordered = false
            l.isEditable = false
            l.drawsBackground = false
            addSubview(l)
        }
        languageServerButton.isBordered = false
        languageServerButton.font = Theme.uiFontSmall
        languageServerButton.target = self
        languageServerButton.action = #selector(showDiagnostics)
        languageServerButton.isHidden = true
        addSubview(languageServerButton)
    }

    func updateCursor(line: Int, col: Int) {
        lineColLabel.stringValue = "Ln \(line), Col \(col)"
        needsLayout = true
    }

    func updateLanguage(_ lang: DocumentLanguage) {
        langLabel.stringValue = lang.displayName
        needsLayout = true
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
        needsLayout = true
    }

    @objc private func showDiagnostics() {
        onShowDiagnostics?()
    }
}
