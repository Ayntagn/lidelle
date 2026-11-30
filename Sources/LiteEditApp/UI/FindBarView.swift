import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor

protocol FindBarDelegate: AnyObject {
    func findBarNext(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarPrev(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool)
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool)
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
    private let optionsBtn = NSButton()
    private let searchBtn = NSButton()
    private let closeReplaceBtn = NSButton()
    private var showReplace = false
    private var short = false
    private var narrow = false
    private var tight = false
    private var compactShowsReplacement = false
    private var searchRow: NSStackView!
    private var replaceRow: NSStackView!
    private var replacementTop: NSLayoutConstraint!
    private var searchHeight: NSLayoutConstraint!
    private var replacementHeight: NSLayoutConstraint!
    private var buttonHeights: [NSLayoutConstraint] = []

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
        configure(optionsBtn, symbol: "ellipsis", tip: L10n.text("Find Options"), action: #selector(showOptions))
        configure(searchBtn, symbol: "magnifyingglass", tip: L10n.text("Find"), action: #selector(showSearchRow))
        configure(closeReplaceBtn, symbol: "xmark", tip: L10n.text("Close Find"), action: #selector(doClose))

        searchRow = NSStackView(views: [expandBtn, optionsBtn, searchField, matchLabel, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn])
        replaceRow = NSStackView(views: [searchBtn, replaceField, replBtn, replAllBtn, closeReplaceBtn])
        replaceRow.isHidden = true
        optionsBtn.isHidden = true
        searchBtn.isHidden = true
        closeReplaceBtn.isHidden = true
        for row in [searchRow!, replaceRow!] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.alignment = .centerY
            row.spacing = 3
            addSubview(row)
        }
        searchRow.setVisibilityPriority(.init(500), for: matchLabel)
        searchRow.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        for button in [expandBtn, optionsBtn, caseBtn, regexBtn, prevBtn, nextBtn, closeBtn, searchBtn, closeReplaceBtn] {
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            buttonHeights.append(button.heightAnchor.constraint(equalToConstant: 23))
        }
        NSLayoutConstraint.activate(buttonHeights)

        replacementTop = replaceRow.topAnchor.constraint(equalTo: topAnchor, constant: 34)
        searchHeight = searchRow.heightAnchor.constraint(equalToConstant: 34)
        replacementHeight = replaceRow.heightAnchor.constraint(equalToConstant: 32)
        NSLayoutConstraint.activate([
            searchRow.topAnchor.constraint(equalTo: topAnchor),
            searchRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            searchRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            searchHeight,
            matchLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 85),
            replacementTop,
            replaceRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            replaceRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            replacementHeight,
        ])
    }

    private func setSymbol(_ name: String, on button: NSButton) {
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    }

    func activate() { showSearchRow() }

    func adapt(to size: NSSize) {
        let compactWidth = size.width < 230
        if compactWidth != narrow {
            narrow = compactWidth
            for view in [expandBtn, caseBtn, regexBtn, matchLabel] { view.isHidden = narrow }
            optionsBtn.isHidden = !narrow
        }
        let useIcons = size.width < 205
        if (replBtn.imagePosition == .imageOnly) != useIcons {
            setSymbol("arrow.clockwise", on: replBtn)
            setSymbol("arrow.2.squarepath", on: replAllBtn)
            for button in [replBtn, replAllBtn] {
                button.imagePosition = useIcons ? .imageOnly : .noImage
                button.isBordered = !useIcons
            }
        }
        let compactHeight = size.height < 34
        if compactHeight != tight {
            tight = compactHeight
            searchHeight.constant = tight ? 18 : 34
            replacementHeight.constant = tight ? 18 : 32
            for control in [searchField, replaceField, replBtn, replAllBtn] as [NSControl] {
                control.controlSize = tight ? .mini : .small
            }
            for height in buttonHeights { height.constant = tight ? 17 : 23 }
        }
        let singleRow = size.height < 66
        if singleRow != short {
            short = singleRow
            compactShowsReplacement = short && showReplace && searchField.currentEditor() == nil
        }
        updateRows()
    }

    private func updateRows() {
        searchRow.isHidden = short && compactShowsReplacement
        replaceRow.isHidden = short ? !compactShowsReplacement : !showReplace
        searchBtn.isHidden = !short
        closeReplaceBtn.isHidden = !short
        replacementTop.constant = short ? (tight ? 0 : 1) : 34
    }

    @objc private func showSearchRow() {
        compactShowsReplacement = false
        updateRows()
        window?.makeFirstResponder(searchField)
    }

    @objc private func showOptions() {
        let menu = NSMenu()
        for (button, action) in [(caseBtn, #selector(toggleCase)), (regexBtn, #selector(toggleRegex)),
                                 (expandBtn, #selector(toggleReplace))] {
            let item = NSMenuItem(title: button.toolTip ?? "", action: action, keyEquivalent: "")
            item.target = self
            let replaceVisible = short ? compactShowsReplacement : showReplace
            item.state = button === expandBtn ? (replaceVisible ? .on : .off) : button.state
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: optionsBtn.bounds.minX, y: optionsBtn.bounds.minY), in: optionsBtn)
    }

    @objc private func toggleCase() { flip(caseBtn) }
    @objc private func toggleRegex() { flip(regexBtn) }
    private func flip(_ button: FindOptionButton) {
        button.state = button.state == .on ? .off : .on
        toggleOption(button)
    }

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
        delegate?.findBarReplace(searchField.stringValue, with: replaceField.stringValue,
                                 caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on)
        refreshCount()
    }
    @objc private func doReplaceAll() {
        delegate?.findBarReplaceAll(searchField.stringValue, with: replaceField.stringValue,
                                    caseSensitive: caseBtn.state == .on, regex: regexBtn.state == .on)
        refreshCount()
    }
    @objc private func toggleReplace() {
        showReplace = short ? !compactShowsReplacement : !showReplace
        setSymbol(showReplace ? "chevron.down" : "chevron.right", on: expandBtn)
        expandBtn.setAccessibilityValue(showReplace ? 1 : 0)
        invalidateIntrinsicContentSize()
        onHeightChange?(intrinsicContentSize.height)
        compactShowsReplacement = short && showReplace
        updateRows()
        if short, showReplace { window?.makeFirstResponder(replaceField) }
        if !showReplace, replaceField.currentEditor() != nil { activate() }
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
