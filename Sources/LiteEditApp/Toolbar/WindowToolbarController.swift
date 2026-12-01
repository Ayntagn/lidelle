import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor

@MainActor
final class WindowToolbarController: NSObject, NSToolbarDelegate {
    private let splitView: NSSplitView
    private weak var coordinator: WindowCoordinator?
    private let projectTitle = WorkspaceToolbarLabel(labelWithString: "Lidelle")
    private let branchTitle = WorkspaceToolbarLabel(labelWithString: "")
    let toolbar = NSToolbar(identifier: "LiteEdit.Workspace")
    private let inspectorSeparator: NSToolbarItem.Identifier = {
        if #available(macOS 14.0, *) { return .inspectorTrackingSeparator }
        return NSToolbarItem.Identifier("LiteEdit.Toolbar.InspectorTrackingSeparator")
    }()

    init(splitView: NSSplitView, coordinator: WindowCoordinator) {
        self.splitView = splitView
        self.coordinator = coordinator
        super.init()
        let themeManager = coordinator.themeManager
        projectTitle.colorForAppearance = { themeManager.palette(for: $0).foreground }
        branchTitle.colorForAppearance = { themeManager.palette(for: $0).gutterText }
        refreshAppearance()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        if #available(macOS 15.0, *) { toolbar.allowsDisplayModeCustomization = false }
    }

    func updateTitle(_ title: String, branch: String?) {
        projectTitle.stringValue = title
        projectTitle.toolTip = L10n.format("%1$@ · Quick Open (⌘P)", title)
        projectTitle.setAccessibilityLabel(projectTitle.toolTip)
        branchTitle.stringValue = branch ?? ""
        branchTitle.toolTip = branch.map { L10n.format("%@ · Switch Branch…", $0) }
        branchTitle.setAccessibilityLabel(branchTitle.toolTip)
        branchTitle.isHidden = branch == nil
    }

    func refreshAppearance() {
        projectTitle.updateColor()
        branchTitle.updateColor()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .workspaceTitle, .flexibleSpace, inspectorSeparator]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .sidebarTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: 0)
        case inspectorSeparator:
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: 1)
        case .workspaceTitle:
            return titleItem()
        default:
            return nil
        }
    }

    private func titleItem() -> NSToolbarItem {
        projectTitle.font = .systemFont(ofSize: 13, weight: .bold)
        branchTitle.font = Theme.uiFontSmall
        projectTitle.configureAction { [weak self] in self?.openQuickOpen() }
        branchTitle.configureAction { [weak self] in self?.coordinator?.runGitCommand(.gitSwitchBranch) }
        branchTitle.isHidden = branchTitle.stringValue.isEmpty
        let text = NSStackView(views: [projectTitle, branchTitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        text.detachesHiddenViews = true
        let item = NSToolbarItem(itemIdentifier: .workspaceTitle)
        item.label = L10n.text("Project or Document")
        item.isBordered = false
        item.view = text
        item.target = self
        item.action = #selector(openQuickOpen)
        item.visibilityPriority = .high
        return item
    }

    @objc private func openQuickOpen() { coordinator?.showQuickOpen() }
}

private final class WorkspaceToolbarLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    var colorForAppearance: ((NSAppearance) -> NSColor)?
    private var activate: (() -> Void)?

    func configureAction(_ action: @escaping () -> Void) {
        guard activate == nil else { return }
        activate = action
        lineBreakMode = .byTruncatingMiddle
        widthAnchor.constraint(lessThanOrEqualToConstant: 195).isActive = true
        setAccessibilityRole(.link)
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(didClick)))
    }

    @objc private func didClick() { activate?() }

    override func accessibilityPerformPress() -> Bool {
        guard let activate else { return false }
        activate()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    func updateColor() {
        if let colorForAppearance {
            textColor = colorForAppearance(window?.effectiveAppearance ?? effectiveAppearance)
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let workspaceTitle = Self("LiteEdit.Toolbar.WorkspaceTitle")
}
