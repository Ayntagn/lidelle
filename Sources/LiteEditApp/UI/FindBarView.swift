import AppKit
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

protocol FindBarDelegate: AnyObject {
    func findBarNext(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarPrev(_ text: String, caseSensitive: Bool, regex: Bool)
    func findBarReplace(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool)
    func findBarReplaceAll(_ search: String, with replacement: String, caseSensitive: Bool, regex: Bool)
    func findBarDismissed()
    func findBarMatchPosition(_ text: String, caseSensitive: Bool, regex: Bool) -> (current: Int, total: Int, selection: NSRange?)
}

final class FindBarView: NSView, NSTextFieldDelegate {
    weak var delegate: FindBarDelegate?
    var onHeightChange: ((CGFloat) -> Void)?

    let searchField = NSTextField()
    let replaceField = NSTextField()
    private let matchLabel = NSTextField(labelWithString: "")
    private let replaceHint = NSTextField(labelWithString: L10n.text("↩ Replace · ⌘↩ All"))
    private let caseButton = FindOptionButton(title: "Aa", label: L10n.text("Case Sensitive"), shortcut: "⌥⌘C")
    private let regexButton = FindOptionButton(title: ".*", label: L10n.text("Regular Expression"), shortcut: "⌥⌘R")
    private(set) var showsReplacement = false
    private var showsReplacementInSingleRow = false
    private var isSingleRow = false
    private var usesMiniControls = false
    private var searchRow: NSStackView!
    private var replaceRow: NSStackView!
    private var replacementTop: NSLayoutConstraint!
    private var searchHeight: NSLayoutConstraint!
    private var replacementHeight: NSLayoutConstraint!
    private var matchSelection: NSRange?
    private var totalMatches = 0
    private var pendingCountRefresh: DispatchWorkItem?

    var isCaseSensitive: Bool { caseButton.state == .on }
    var usesRegularExpression: Bool { regexButton.state == .on }
    var isComposing: Bool {
        guard let window else { return false }
        return FieldEditorFocus.capture(in: window, within: self)?.isComposing == true
    }
    var hasFocus: Bool {
        guard let window else { return false }
        return FieldEditorFocus.control(in: window)?.isDescendant(of: self) == true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: showsReplacement ? 66 : 34)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        for (field, label) in [(searchField, "Find"), (replaceField, "Replace")] {
            field.placeholderString = L10n.text(label)
            field.setAccessibilityLabel(L10n.text(label))
            field.delegate = self
            field.controlSize = .small
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.cell?.usesSingleLineMode = true
            field.font = Theme.uiFont
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        matchLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        matchLabel.textColor = .secondaryLabelColor
        matchLabel.alignment = .right
        matchLabel.isHidden = true
        replaceHint.font = Theme.uiFontSmall
        replaceHint.textColor = .secondaryLabelColor

        for option in [caseButton, regexButton] {
            option.target = self
            option.action = #selector(toggleOption(_:))
            option.widthAnchor.constraint(equalToConstant: 24).isActive = true
            option.heightAnchor.constraint(equalToConstant: 18).isActive = true
        }

        searchRow = NSStackView(views: [searchField, matchLabel, caseButton, regexButton])
        replaceRow = NSStackView(views: [replaceField, replaceHint])
        replaceRow.isHidden = true
        for row in [searchRow!, replaceRow!] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.alignment = .centerY
            row.spacing = 4
            addSubview(row)
        }
        replacementTop = replaceRow.topAnchor.constraint(equalTo: topAnchor, constant: 34)
        searchHeight = searchRow.heightAnchor.constraint(equalToConstant: 34)
        replacementHeight = replaceRow.heightAnchor.constraint(equalToConstant: 32)
        NSLayoutConstraint.activate([
            searchRow.topAnchor.constraint(equalTo: topAnchor),
            searchRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            searchRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            searchHeight,
            replacementTop,
            replaceRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            replaceRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            replacementHeight,
        ])
    }

    func activate() {
        guard !isComposing else { return }
        showsReplacementInSingleRow = false
        updateRows()
        window?.makeFirstResponder(searchField)
    }

    func adapt(to size: NSSize) {
        let narrow = size.width < 136
        caseButton.isHidden = narrow
        regexButton.isHidden = narrow
        replaceHint.isHidden = size.width < replaceHint.intrinsicContentSize.width + 62

        let useMiniControls = size.height < 34
        if usesMiniControls != useMiniControls {
            usesMiniControls = useMiniControls
            searchHeight.constant = useMiniControls ? 18 : 34
            replacementHeight.constant = useMiniControls ? 18 : 32
            for field in [searchField, replaceField] { field.controlSize = useMiniControls ? .mini : .small }
        }
        let singleRow = size.height < 66
        if singleRow && !isSingleRow && showsReplacement {
            if replaceField.currentEditor() != nil { showsReplacementInSingleRow = true }
            if searchField.currentEditor() != nil { showsReplacementInSingleRow = false }
        }
        isSingleRow = singleRow
        updateRows()
    }

    private func updateRows() {
        searchRow.isHidden = isSingleRow && showsReplacement && showsReplacementInSingleRow
        replaceRow.isHidden = !showsReplacement || (isSingleRow && !showsReplacementInSingleRow)
        replacementTop.constant = isSingleRow ? 0 : 34
    }

    func toggleReplacement(forceOpen: Bool = false) {
        guard !isComposing else { return }
        showsReplacement = forceOpen || !(isSingleRow ? showsReplacementInSingleRow : showsReplacement)
        showsReplacementInSingleRow = showsReplacement
        updateRows()
        invalidateIntrinsicContentSize()
        onHeightChange?(intrinsicContentSize.height)
        window?.makeFirstResponder(showsReplacement ? replaceField : searchField)
    }

    func toggleCase() { flip(caseButton) }
    func toggleRegex() { flip(regexButton) }

    private func flip(_ button: FindOptionButton) {
        guard !isComposing else { return }
        button.state = button.state == .on ? .off : .on
        toggleOption(button)
    }

    @objc private func toggleOption(_ sender: FindOptionButton) {
        sender.updateTint()
        refreshCount()
    }

    func navigate(backwards: Bool) {
        guard !isComposing else { return }
        let query = searchField.stringValue
        if backwards { delegate?.findBarPrev(query, caseSensitive: isCaseSensitive, regex: usesRegularExpression) }
        else { delegate?.findBarNext(query, caseSensitive: isCaseSensitive, regex: usesRegularExpression) }
        if superview != nil { refreshCount() }
    }

    private func replace(all: Bool) {
        let query = searchField.stringValue
        let replacement = replaceField.stringValue
        if all {
            delegate?.findBarReplaceAll(query, with: replacement, caseSensitive: isCaseSensitive, regex: usesRegularExpression)
        } else {
            delegate?.findBarReplace(query, with: replacement, caseSensitive: isCaseSensitive, regex: usesRegularExpression)
        }
        refreshCount()
    }

    override func cancelOperation(_ sender: Any?) {
        if !isComposing { delegate?.findBarDismissed() }
    }

    func refreshCount() {
        pendingCountRefresh?.cancel()
        pendingCountRefresh = nil
        guard !isComposing else { return }
        let query = searchField.stringValue
        let position = delegate?.findBarMatchPosition(query, caseSensitive: isCaseSensitive,
                                                      regex: usesRegularExpression) ?? (current: 0, total: 0, selection: nil)
        matchSelection = position.selection
        totalMatches = position.total
        updateMatchLabel(current: position.current)
    }

    func editorSelectionChanged(to selection: NSRange) {
        guard let matchSelection, matchSelection != selection else { return }
        self.matchSelection = nil
        updateMatchLabel(current: 0)
    }

    func scheduleCountRefresh() {
        guard !searchField.stringValue.isEmpty else { return }
        pendingCountRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.superview != nil else { return }
            self.refreshCount()
        }
        pendingCountRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func updateMatchLabel(current: Int) {
        let hasQuery = !searchField.stringValue.isEmpty
        matchLabel.isHidden = !hasQuery
        matchLabel.stringValue = hasQuery ? "\(current)/\(totalMatches)" : ""
        let description = current > 0
            ? L10n.format("Match %ld of %ld", current, totalMatches)
            : L10n.count(totalMatches, singular: "%ld match", plural: "%ld matches")
        matchLabel.toolTip = hasQuery ? description : nil
        matchLabel.setAccessibilityLabel(hasQuery ? description : nil)
    }

    func handleFieldKey(_ event: NSEvent) -> Bool {
        guard let window, hasFocus, !isComposing else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 53, modifiers.isEmpty {
            cancelOperation(nil)
            return true
        }
        guard event.keyCode == 36 || event.keyCode == 76 else { return false }
        let field = FieldEditorFocus.control(in: window)
        if field === searchField, modifiers.isEmpty || modifiers == .shift {
            navigate(backwards: modifiers == .shift)
            return true
        }
        if field === replaceField, modifiers.isEmpty || modifiers == .command || modifiers == [.command, .option] {
            replace(all: !modifiers.isEmpty)
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        if (notification.object as? NSTextField) === searchField { refreshCount() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if selector == #selector(insertNewline(_:)) {
            if control === replaceField { replace(all: false) } else { navigate(backwards: false) }
            return true
        }
        if selector == #selector(cancelOperation(_:)) {
            cancelOperation(nil)
            return true
        }
        return false
    }
}

private final class FindOptionButton: NSButton {
    init(title: String, label: String, shortcut: String) {
        super.init(frame: .zero)
        self.title = title
        toolTip = "\(label) (\(shortcut))"
        setAccessibilityLabel(label)
        isBordered = false
        controlSize = .small
        setButtonType(.pushOnPushOff)
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateTint() {
        let color = state == .on ? NSColor.controlAccentColor : .secondaryLabelColor
        attributedTitle = NSAttributedString(string: title, attributes: [.font: Theme.uiFontSmall, .foregroundColor: color])
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if state == .on {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}
