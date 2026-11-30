import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor

@MainActor
final class WindowToolbarController: NSObject, NSToolbarDelegate {
    private let splitView: NSSplitView
    private weak var coordinator: WindowCoordinator?
    private let projectTitle = WorkspaceToolbarLabel(labelWithString: "LiteEdit")
    private let branchTitle = WorkspaceToolbarLabel(labelWithString: "")
    private let projectButton = NSButton(title: "", target: nil, action: nil)
    private let branchButton = NSButton(title: "", target: nil, action: nil)
    private let branchRow = NSView()
    private let headerIcon = NSImageView()
    let toolbar = NSToolbar(identifier: "LiteEdit.Workspace")
    private let inspectorSeparator: NSToolbarItem.Identifier = {
        if #available(macOS 14.0, *) { return .inspectorTrackingSeparator }
        return NSToolbarItem.Identifier("LiteEdit.Toolbar.InspectorTrackingSeparator")
    }()

    init(splitView: NSSplitView, coordinator: WindowCoordinator) {
        self.splitView = splitView
        self.coordinator = coordinator
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        if #available(macOS 15.0, *) { toolbar.allowsDisplayModeCustomization = false }
    }

    func updateTitle(_ title: String, branch: String?) {
        projectTitle.stringValue = title
        projectButton.toolTip = L10n.format("%1$@ · Quick Open (⌘P)", title)
        projectButton.setAccessibilityLabel(projectButton.toolTip)
        branchTitle.stringValue = branch ?? ""
        branchButton.toolTip = branch.map { L10n.format("%@ · Switch Branch…", $0) }
        branchButton.setAccessibilityLabel(branchButton.toolTip)
        branchRow.isHidden = branch == nil
        headerIcon.image = WorkspaceIconBadge(symbol: branch == nil ? "folder" : "arrow.triangle.branch")
            .image(size: 14, colored: true)
    }

    func refresh() {
        guard let coordinator else { return }
        for item in toolbar.items {
            switch item.itemIdentifier {
            case .sidebar:
                item.toolTip = coordinator.isSidebarVisible ? L10n.text("Hide Sidebar (⌘B)") : L10n.text("Show Sidebar (⌘B)")
            case .inspector:
                item.toolTip = coordinator.isInspectorVisible ? L10n.text("Hide Inspector (⌘⌥I)") : L10n.text("Show Inspector (⌘⌥I)")
            default:
                break
            }
        }
    }

    func refreshAppearance() {
        projectTitle.updateColor()
        branchTitle.updateColor()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .sidebarTrackingSeparator, .workspaceTitle, .flexibleSpace, inspectorSeparator, .inspector]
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
        case .sidebar:
            return button(identifier, L10n.text("Toggle Sidebar"), "sidebar.leading", #selector(toggleSidebar))
        case .inspector:
            return button(identifier, L10n.text("Toggle Inspector"), "sidebar.trailing", #selector(toggleInspector))
        default:
            return nil
        }
    }

    private func titleItem() -> NSToolbarItem {
        projectTitle.font = .systemFont(ofSize: 13, weight: .bold)
        projectTitle.semanticColor = .labelColor
        branchTitle.font = Theme.uiFontSmall
        branchTitle.semanticColor = .secondaryLabelColor
        let projectRow = NSView()
        configureTitleRow(projectRow, label: projectTitle, button: projectButton,
                          action: #selector(openQuickOpen), height: 16)
        configureTitleRow(branchRow, label: branchTitle, button: branchButton,
                          action: #selector(switchGitBranch), height: 14)
        branchRow.isHidden = branchTitle.stringValue.isEmpty
        let text = NSStackView(views: [projectRow, branchRow])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        text.detachesHiddenViews = true

        headerIcon.setAccessibilityElement(false)
        headerIcon.widthAnchor.constraint(equalToConstant: 17).isActive = true
        headerIcon.heightAnchor.constraint(equalToConstant: 17).isActive = true
        let header = NSStackView(views: [headerIcon, text])
        header.alignment = .centerY
        header.spacing = 5
        let item = NSToolbarItem(itemIdentifier: .workspaceTitle)
        item.label = L10n.text("Project or Document")
        item.isBordered = false
        item.view = header
        item.target = self
        item.action = #selector(openQuickOpen)
        item.visibilityPriority = .high
        return item
    }

    private func configureTitleRow(_ row: NSView, label: NSTextField, button: NSButton,
                                   action: Selector, height: CGFloat) {
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        button.isBordered = false
        button.target = self
        button.action = action
        for view in [label, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: row.topAnchor),
                view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            ])
        }
        row.widthAnchor.constraint(equalToConstant: 195).isActive = true
        row.heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    private func button(_ id: NSToolbarItem.Identifier, _ title: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = title
        item.image = WorkspaceIconBadge(symbol: symbol).image(size: 16, colored: true)
        item.isBordered = false
        item.target = self
        item.action = action
        item.visibilityPriority = .high
        return item
    }

    @objc private func openQuickOpen() { coordinator?.showQuickOpen() }
    @objc private func switchGitBranch() { coordinator?.runGitCommand(.gitSwitchBranch) }
    @objc private func toggleSidebar() { coordinator?.toggleSidebar() }
    @objc private func toggleInspector() { coordinator?.toggleInspector() }
}

private final class WorkspaceToolbarLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
    var semanticColor: NSColor = .labelColor

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    func updateColor() {
        (window?.effectiveAppearance ?? effectiveAppearance).performAsCurrentDrawingAppearance {
            textColor = semanticColor.usingColorSpace(.sRGB)
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let sidebar = Self("LiteEdit.Toolbar.Sidebar")
    static let workspaceTitle = Self("LiteEdit.Toolbar.WorkspaceTitle")
    static let inspector = Self("LiteEdit.Toolbar.Inspector")
}
