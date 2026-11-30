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

final class FindBarView: AppearanceBackgroundView, NSSearchFieldDelegate {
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
        wantsLayer = true
        fillColor = Theme.findBarBg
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

        searchField.placeholderString = "Find"
        searchField.setAccessibilityLabel("Find")
        searchField.delegate = self
        searchField.controlSize = .small
        replaceField.placeholderString = "Replace"
        replaceField.setAccessibilityLabel("Replace")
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

        configure(expandBtn, symbol: "chevron.right", tip: "Toggle Replace", action: #selector(toggleReplace))
        configure(caseBtn, title: "Aa", tip: "Case Sensitive", action: #selector(toggleOption(_:)))
        configure(regexBtn, title: ".*", tip: "Regular Expression", action: #selector(toggleOption(_:)))
        for option in [caseBtn, regexBtn] {
            option.isBordered = false
            option.setButtonType(.pushOnPushOff)
            option.updateTint()
        }
        configure(prevBtn, symbol: "chevron.up", tip: "Previous Match", action: #selector(doPrev))
        configure(nextBtn, symbol: "chevron.down", tip: "Next Match", action: #selector(doNext))
        configure(closeBtn, symbol: "xmark", tip: "Close Find", action: #selector(doClose))
        configure(replBtn, title: "Replace", tip: "Replace", action: #selector(doReplace))
        configure(replAllBtn, title: "All", tip: "Replace All", action: #selector(doReplaceAll))

        let searchRow = NSStackView(views: [expandBtn, searchField, matchLabel, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn])
        let replacement = NSStackView(views: [replaceField, replBtn, replAllBtn])
        replaceRow = replacement
        replacement.isHidden = true
        for row in [searchRow, replacement] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.alignment = .centerY
            row.spacing = 4
            addSubview(row)
        }
        searchRow.setVisibilityPriority(.init(500), for: matchLabel)
        searchRow.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        for button in [expandBtn, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn] {
            button.widthAnchor.constraint(equalToConstant: 23).isActive = true
            button.heightAnchor.constraint(equalToConstant: 23).isActive = true
        }

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
            searchRow.topAnchor.constraint(equalTo: topAnchor),
            searchRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            searchRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            searchRow.heightAnchor.constraint(equalToConstant: 34),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 68),
            matchLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 85),
            replacement.topAnchor.constraint(equalTo: searchRow.bottomAnchor),
            replacement.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            replacement.trailingAnchor.constraint(equalTo: searchRow.trailingAnchor),
            replacement.heightAnchor.constraint(equalToConstant: 32),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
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
        isHidden = true
        delegate?.findBarDismissed()
    }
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

    private func refreshCount() {
        let t = searchField.stringValue
        guard !t.isEmpty else {
            matchLabel.stringValue = ""
            matchLabel.toolTip = nil
            return
        }
        let n = delegate?.findBarMatchCount(t, caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on) ?? 0
        matchLabel.stringValue = "\(n) match\(n == 1 ? "" : "es")"
        matchLabel.toolTip = matchLabel.stringValue
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ n: Notification) {
        if (n.object as? NSTextField) === searchField { refreshCount() }
    }

    func control(_ control: NSControl, textView tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(insertNewline(_:)) { doNext(); return true }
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
