import AppKit
import LiteEditEditor

final class WindowToolbarController: NSObject, NSToolbarDelegate, NSToolbarItemValidation {
    private let splitView: NSSplitView
    private weak var coordinator: WindowCoordinator?
    private let projectTitle = NSButton(title: "LiteEdit", target: nil, action: nil)
    private let branchPill = NSButton(title: "", target: nil, action: nil)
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
        toolbar.centeredItemIdentifiers = [.workspaceTitle, .quickOpen]
        if #available(macOS 15.0, *) { toolbar.allowsDisplayModeCustomization = false }
    }

    func updateTitle(_ title: String, branch: String?) {
        projectTitle.title = title
        projectTitle.toolTip = "\(title) · Quick Open (⌘P)"
        branchPill.title = branch ?? ""
        branchPill.toolTip = branch.map { "Git branch \($0) · Quick Open (⌘P)" }
        branchPill.isHidden = branch == nil
    }

    func refresh() {
        guard let coordinator else { return }
        if #available(macOS 15.0, *) {
            toolbar.items.first { $0.itemIdentifier == .preview }?.isHidden = !coordinator.canToggleMarkdownPreview
        } else {
            updatePreviewAvailability(coordinator.canToggleMarkdownPreview)
        }
        for item in toolbar.items {
            switch item.itemIdentifier {
            case .sidebar:
                item.toolTip = coordinator.isSidebarVisible ? "Hide Sidebar (⌘B)" : "Show Sidebar (⌘B)"
            case .inspector:
                item.toolTip = coordinator.isInspectorVisible ? "Hide Inspector (⌘⌥I)" : "Show Inspector (⌘⌥I)"
            case .drawer:
                item.toolTip = coordinator.isDrawerVisible ? "Hide Utility Drawer (⌘⇧Y)" : "Show Utility Drawer (⌘⇧Y)"
            case .preview:
                item.toolTip = coordinator.showsMarkdownPreview ? "Hide Markdown Preview (⌘⇧V)" : "Show Markdown Preview (⌘⇧V)"
            case .blame:
                item.toolTip = coordinator.showsGitBlame ? "Hide Git Blame (⌘⇧B)" : "Show Git Blame (⌘⇧B)"
            default:
                break
            }
        }
        toolbar.validateVisibleItems()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let items = toolbarAllowedItemIdentifiers(toolbar)
        if #available(macOS 15.0, *) { return items }
        return coordinator?.canToggleMarkdownPreview == true ? items : items.filter { $0 != .preview }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .sidebarTrackingSeparator, .flexibleSpace, .workspaceTitle, .quickOpen, .flexibleSpace,
         .preview, .blame, .drawer, inspectorSeparator, .inspector]
    }

    private func updatePreviewAvailability(_ available: Bool) {
        let identifiers = toolbar.items.map(\.itemIdentifier)
        if available, !identifiers.contains(.preview), let index = identifiers.firstIndex(of: .blame) {
            toolbar.insertItem(withItemIdentifier: .preview, at: index)
        } else if !available, let index = identifiers.firstIndex(of: .preview) {
            toolbar.removeItem(at: index)
        }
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
            return button(identifier, "Toggle Sidebar", "sidebar.leading", "⌘B")
        case .inspector:
            return button(identifier, "Toggle Inspector", "sidebar.trailing", "⌘⌥I")
        case .quickOpen:
            return button(identifier, "Quick Open", "magnifyingglass", "⌘P")
        case .preview:
            let item = button(identifier, "Markdown Preview", "doc.richtext", "⌘⇧V")
            if #available(macOS 15.0, *) { item.isHidden = coordinator?.canToggleMarkdownPreview != true }
            return item
        case .blame:
            return button(identifier, "Git Blame", "person.text.rectangle", "⌘⇧B")
        case .drawer:
            return button(identifier, "Toggle Utility Drawer", "rectangle.bottomthird.inset.filled", "⌘⇧Y")
        default:
            return nil
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let coordinator else { return false }
        switch item.itemIdentifier {
        case .preview: return coordinator.canToggleMarkdownPreview
        case .blame: return coordinator.canToggleGitBlame || coordinator.showsGitBlame
        default: return true
        }
    }

    private func titleItem() -> NSToolbarItem {
        projectTitle.font = Theme.uiTitleFont
        projectTitle.isBordered = false
        projectTitle.lineBreakMode = .byTruncatingMiddle
        projectTitle.setAccessibilityLabel("Project or document title, Quick Open")
        branchPill.font = .systemFont(ofSize: 11, weight: .medium)
        branchPill.bezelStyle = .rounded
        branchPill.controlSize = .small
        branchPill.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git branch")
        branchPill.imagePosition = .imageLeading
        branchPill.lineBreakMode = .byTruncatingMiddle
        branchPill.isHidden = true
        for control in [projectTitle, branchPill] {
            control.target = self
            control.action = #selector(openQuickOpen)
        }
        let title = NSStackView(views: [projectTitle, branchPill])
        title.spacing = 6
        title.alignment = .centerY
        title.detachesHiddenViews = true
        projectTitle.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        branchPill.widthAnchor.constraint(lessThanOrEqualToConstant: 145).isActive = true

        let item = NSToolbarItem(itemIdentifier: .workspaceTitle)
        item.label = "Project or Document"
        item.isBordered = false
        item.view = title
        item.target = self
        item.action = #selector(openQuickOpen)
        return item
    }

    private func button(_ id: NSToolbarItem.Identifier, _ title: String, _ symbol: String, _ shortcut: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = title
        item.toolTip = "\(title) (\(shortcut))"
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.isBordered = true
        item.target = self
        item.action = #selector(press(_:))
        if id == .sidebar || id == .inspector { item.visibilityPriority = .high }
        return item
    }

    @objc private func openQuickOpen() { coordinator?.showQuickOpen() }

    @objc private func press(_ item: NSToolbarItem) {
        switch item.itemIdentifier {
        case .sidebar: coordinator?.toggleSidebar()
        case .inspector: coordinator?.toggleInspector()
        case .drawer: coordinator?.toggleUtilityDrawer()
        case .preview: coordinator?.toggleMarkdownPreview()
        case .blame: coordinator?.toggleGitBlame()
        case .quickOpen: openQuickOpen()
        default: break
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let sidebar = Self("LiteEdit.Toolbar.Sidebar")
    static let workspaceTitle = Self("LiteEdit.Toolbar.WorkspaceTitle")
    static let quickOpen = Self("LiteEdit.Toolbar.QuickOpen")
    static let preview = Self("LiteEdit.Toolbar.MarkdownPreview")
    static let blame = Self("LiteEdit.Toolbar.Blame")
    static let drawer = Self("LiteEdit.Toolbar.Drawer")
    static let inspector = Self("LiteEdit.Toolbar.Inspector")
}
