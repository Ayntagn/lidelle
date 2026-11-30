import AppKit
import LiteEditCore

enum SidebarPanel: Int, CaseIterable {
    case explorer, sourceControl, search

    var id: PanelID {
        switch self {
        case .explorer: return PanelID("explorer")
        case .search: return PanelID("search")
        case .sourceControl: return PanelID("sourceControl")
        }
    }

    var command: CommandID {
        switch self {
        case .explorer: return .showExplorer
        case .search: return .showSearch
        case .sourceControl: return .showSourceControl
        }
    }

    var title: String {
        switch self {
        case .explorer: return "Files"
        case .search: return "Search"
        case .sourceControl: return "Source Control"
        }
    }

    var symbol: String {
        switch self {
        case .explorer: return "folder"
        case .search: return "magnifyingglass"
        case .sourceControl: return "arrow.triangle.branch"
        }
    }

    var module: ModuleID? {
        switch self {
        case .explorer: return nil
        case .search: return .search
        case .sourceControl: return .sourceControl
        }
    }

    var shortcut: String {
        switch self {
        case .explorer: return "E"
        case .search: return "F"
        case .sourceControl: return "G"
        }
    }
}

@MainActor
final class SidebarPanelHost: AppearanceBackgroundView {
    var onSelect: ((SidebarPanel) -> Void)?
    private let content = NSView()
    private let switcher = IconSwitcher(items: SidebarPanel.allCases.map { panel in
        .init(title: "\(L10n.text(panel.title)) (⌘⇧\(panel.shortcut))", symbol: panel.symbol,
              selectedSymbol: panel == .explorer ? "folder.fill" : nil)
    }, label: L10n.text("Navigator"))

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        switcher.onSelect = { [weak self] index in
            guard let panel = SidebarPanel(rawValue: index) else { return }
            self?.onSelect?(panel)
        }

        let divider = NSBox()
        divider.boxType = .separator
        for child in [switcher, divider, content] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 1),
            switcher.centerXAnchor.constraint(equalTo: centerXAnchor),
            divider.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 1),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: divider.bottomAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ panel: SidebarPanel, view: NSView) {
        switcher.select(panel.rawValue)
        guard view.superview !== content else { return }
        content.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: content.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
    }

    func setEnabled(_ enabled: Bool, for panel: SidebarPanel) {
        switcher.setEnabled(enabled, at: panel.rawValue)
    }

}

extension CommandID {
    static let showExplorer = CommandID("showExplorer")
    static let showSearch = CommandID("showSearch")
    static let showSourceControl = CommandID("showSourceControl")
}
