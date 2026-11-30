import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class DiskChangeBanner: NSView {
    package enum Action: Int, CaseIterable {
        case reload, compare, keep

        package var title: String {
            switch self {
            case .reload: return "Reload from Disk"
            case .compare: return "Compare with Disk"
            case .keep: return "Keep Local"
            }
        }
    }

    private let message = NSTextField(labelWithString: "")
    private let buttons = NSStackView()
    private let compactActions = NSPopUpButton(frame: .zero, pullsDown: true)
    private var showsActions = false
    private var onAction: ((Action) -> Void)?
    private let rowInset: CGFloat = 9
    private let rowSpacing: CGFloat = 8
    private var actionWidth: CGFloat = 0

    package init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        message.font = Theme.uiFontSmall
        message.lineBreakMode = .byTruncatingTail
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.spacing = 5
        compactActions.controlSize = .small
        compactActions.bezelStyle = .inline
        compactActions.addItem(withTitle: L10n.text("Disk Change Actions"))
        for action in Action.allCases {
            let title = L10n.text(action.title)
            let button = NSButton(title: title, target: self, action: #selector(performAction(_:)))
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.tag = action.rawValue
            buttons.addArrangedSubview(button)
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
            compactActions.menu?.addItem(item)
        }
        actionWidth = buttons.arrangedSubviews.reduce(CGFloat.zero) { $0 + $1.fittingSize.width }
            + buttons.spacing * CGFloat(max(0, buttons.arrangedSubviews.count - 1))

        let row = NSStackView(views: [message, buttons, compactActions])
        row.spacing = rowSpacing
        row.alignment = .centerY
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let actionWidthConstraint = buttons.widthAnchor.constraint(equalToConstant: actionWidth)
        actionWidthConstraint.priority = .init(999)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: rowInset),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -rowInset),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionWidthConstraint,
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package func show(_ state: DocumentDiskState, onAction: ((Action) -> Void)?) {
        self.onAction = onAction
        showsActions = state == .changed
        let title: String
        switch state {
        case .current: title = ""
        case .changed: title = L10n.text("File changed on disk.")
        case .missing: title = L10n.text("File deleted from disk. Save to recreate it.")
        case .unreadable: title = L10n.text("File can no longer be read from disk.")
        }
        message.stringValue = title
        message.toolTip = title
        updateControls()
    }

    package override func layout() {
        updateControls()
        super.layout()
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateControls() {
        let compact = bounds.width < 2 * rowInset + message.fittingSize.width + rowSpacing + actionWidth
        buttons.isHidden = !showsActions || compact
        compactActions.isHidden = !showsActions || !compact
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.13).cgColor
        }
    }

    @objc private func performAction(_ sender: NSButton) {
        if let action = Action(rawValue: sender.tag) { onAction?(action) }
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        if let action = Action(rawValue: sender.tag) { onAction?(action) }
    }
}
