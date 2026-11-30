import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor

protocol FindBarDelegate: AnyObject {
    func findBarNext(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarPrev(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool)
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool)
    func findBarDismissed()
    func findBarMatchCount(_ text: String, caseSensitive: Bool, regex: Bool) -> Int
}

final class FindBarView: NSView, NSSearchFieldDelegate {
    weak var delegate: FindBarDelegate?
    var onHeightChange: ((CGFloat) -> Void)?

    let searchField = NSSearchField()
    let replaceField = NSTextField()
    private let matchLabel  = NSTextField(labelWithString: "")
    private let caseBtn = FindOptionButton()
    private let regexBtn = FindOptionButton()
    private let prevBtn     = NSButton()
    private let nextBtn     = NSButton()
    private let replBtn     = NSButton()
    private let replAllBtn  = NSButton()
    private let closeBtn    = NSButton()
    private let expandBtn   = NSButton()
    private var showReplace  = false
    private var replaceRow: NSView!

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: showReplace ? 66 : 34)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Build

    private func buildUI() {
        func configure(_ button: NSButton, title: String = "", symbol: String? = nil,
                       tip: String, action: Selector) {
            button.title = title
            button.imagePosition = symbol == nil ? .noImage : .imageOnly
            if let symbol { setSymbol(symbol, on: button) }
            button.bezelStyle = symbol == nil ? .rounded : .inline
            button.isBordered = symbol == nil
            button.font = Theme.uiFontSmall
            button.controlSize = .small
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
            button.target = self
            button.action = action
        }

        searchField.placeholderString = L10n.text("Find")
        searchField.setAccessibilityLabel(L10n.text("Find"))
        searchField.delegate = self
        searchField.controlSize = .small
        replaceField.placeholderString = L10n.text("Replace")
        replaceField.setAccessibilityLabel(L10n.text("Replace"))
        replaceField.delegate = self
        replaceField.controlSize = .small
        replaceField.isBezeled = true
        replaceField.bezelStyle = .roundedBezel
        for field in [searchField, replaceField] {
            field.font = Theme.uiFont
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        matchLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        matchLabel.textColor = .secondaryLabelColor
        matchLabel.alignment = .right
        matchLabel.lineBreakMode = .byTruncatingTail

        configure(expandBtn, symbol: "chevron.right", tip: L10n.text("Toggle Replace"), action: #selector(toggleReplace))
        configure(caseBtn, title: "Aa", tip: L10n.text("Case Sensitive"), action: #selector(toggleOption(_:)))
        configure(regexBtn, title: ".*", tip: L10n.text("Regular Expression"), action: #selector(toggleOption(_:)))
        for option in [caseBtn, regexBtn] {
            option.isBordered = false
            option.setButtonType(.pushOnPushOff)
            option.updateTint()
        }
        configure(prevBtn, symbol: "chevron.up", tip: L10n.text("Previous Match"), action: #selector(doPrev))
        configure(nextBtn, symbol: "chevron.down", tip: L10n.text("Next Match"), action: #selector(doNext))
        configure(closeBtn, symbol: "xmark", tip: L10n.text("Close Find"), action: #selector(doClose))
        configure(replBtn, title: L10n.text("Replace"), tip: L10n.text("Replace"), action: #selector(doReplace))
        configure(replAllBtn, title: L10n.text("All"), tip: L10n.text("Replace All"), action: #selector(doReplaceAll))

        let searchRow = NSStackView(views: [expandBtn, searchField, matchLabel, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn])
        let replacement = NSStackView(views: [replaceField, replBtn, replAllBtn])
        replaceRow = replacement
        replacement.isHidden = true
        for row in [searchRow, replacement] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.alignment = .centerY
            row.spacing = 3
            addSubview(row)
        }
        searchRow.setVisibilityPriority(.init(500), for: matchLabel)
        searchRow.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        for button in [expandBtn, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn] {
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            button.heightAnchor.constraint(equalToConstant: 23).isActive = true
        }

        NSLayoutConstraint.activate([
            searchRow.topAnchor.constraint(equalTo: topAnchor),
            searchRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            searchRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            searchRow.heightAnchor.constraint(equalToConstant: 34),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
            matchLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 85),
            replacement.topAnchor.constraint(equalTo: searchRow.bottomAnchor),
            replacement.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            replacement.trailingAnchor.constraint(equalTo: searchRow.trailingAnchor),
            replacement.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private func setSymbol(_ name: String, on button: NSButton) {
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    }

    func activate() { window?.makeFirstResponder(searchField) }

    // MARK: - Actions

    @objc private func doNext() {
        delegate?.findBarNext(searchField.stringValue, caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on)
    }
    @objc private func doPrev() {
        delegate?.findBarPrev(searchField.stringValue, caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on)
    }
    @objc private func doClose() {
        delegate?.findBarDismissed()
    }
    override func cancelOperation(_ sender: Any?) { doClose() }
    @objc private func toggleOption(_ sender: FindOptionButton) {
        sender.updateTint()
        refreshCount()
    }
    @objc private func doReplace() {
        delegate?.findBarReplace(searchField.stringValue, with: replaceField.stringValue, caseSensitive: caseBtn.state == .on)
        refreshCount()
    }
    @objc private func doReplaceAll() {
        delegate?.findBarReplaceAll(searchField.stringValue, with: replaceField.stringValue, caseSensitive: caseBtn.state == .on)
        refreshCount()
    }
    @objc private func toggleReplace() {
        showReplace.toggle()
        replaceRow.isHidden = !showReplace
        setSymbol(showReplace ? "chevron.down" : "chevron.right", on: expandBtn)
        expandBtn.setAccessibilityValue(showReplace ? 1 : 0)
        invalidateIntrinsicContentSize()
        onHeightChange?(intrinsicContentSize.height)
    }

    func refreshCount() {
        let t = searchField.stringValue
        guard !t.isEmpty else {
            _ = delegate?.findBarMatchCount(t, caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on)
            matchLabel.stringValue = ""
            matchLabel.toolTip = nil
            return
        }
        let n = delegate?.findBarMatchCount(t, caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on) ?? 0
        matchLabel.stringValue = L10n.count(n, singular: "%ld match", plural: "%ld matches")
        matchLabel.toolTip = matchLabel.stringValue
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ n: Notification) {
        if (n.object as? NSTextField) === searchField { refreshCount() }
    }

    func control(_ control: NSControl, textView tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard !tv.hasMarkedText() else { return false }
        if sel == #selector(insertNewline(_:)) {
            if control === replaceField { doReplace() } else { doNext() }
            return true
        }
        if sel == #selector(cancelOperation(_:)) { doClose(); return true }
        return false
    }
}


private final class FindOptionButton: NSButton {
    func updateTint() {
        let color = state == .on ? NSColor.controlAccentColor : .secondaryLabelColor
        attributedTitle = NSAttributedString(string: title, attributes: [.font: Theme.uiFontSmall, .foregroundColor: color])
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if state == .on {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 2), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}
