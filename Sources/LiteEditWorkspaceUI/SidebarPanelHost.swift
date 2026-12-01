import LiteEditPluginAPI
import AppKit
import LiteEditCore

package enum SidebarPanel: Int, CaseIterable {
    case explorer, sourceControl, search

    package var id: PanelID {
        switch self {
        case .explorer: return PanelID("explorer")
        case .search: return PanelID("search")
        case .sourceControl: return PanelID("sourceControl")
        }
    }

    package var command: CommandID {
        switch self {
        case .explorer: return .showExplorer
        case .search: return .showSearch
        case .sourceControl: return .showSourceControl
        }
    }

    package var title: String {
        switch self {
        case .explorer: return "Files"
        case .search: return "Search"
        case .sourceControl: return "Source Control"
        }
    }

    package var symbol: String {
        switch self {
        case .explorer: return "folder"
        case .search: return "magnifyingglass"
        case .sourceControl: return "arrow.triangle.branch"
        }
    }

    package var module: ModuleID? {
        switch self {
        case .explorer: return .explorer
        case .search: return .search
        case .sourceControl: return .sourceControl
        }
    }

    package var shortcut: String {
        switch self {
        case .explorer: return "E"
        case .search: return "F"
        case .sourceControl: return "G"
        }
    }

    package var shortcutModifiers: NSEvent.ModifierFlags {
        self == .sourceControl ? [.control, .shift] : [.command, .shift]
    }

    package var commandDescriptor: CommandDescriptor {
        let key = shortcut.lowercased()
        return CommandDescriptor(id: command, title: self == .explorer ? "Explorer" : title, shortcut: key, category: "View",
            keywords: ["sidebar", "navigator", title], shortcutDisplay: shortcutDisplay(key, modifiers: shortcutModifiers))
    }
}

@MainActor
package final class SidebarPanelHost: AppearanceBackgroundView {
    package var onSelect: ((SidebarPanel) -> Void)?
    private let content = NSView()
    private let switcher = IconSwitcher(items: SidebarPanel.allCases.map { panel in
        .init(title: "\(L10n.text(panel.title)) (\(shortcutDisplay(panel.shortcut, modifiers: panel.shortcutModifiers) ?? ""))", symbol: panel.symbol,
              selectedSymbol: panel == .explorer ? "folder.fill" : nil)
    }, label: L10n.text("Navigator"))

    package override init(frame: NSRect) {
        super.init(frame: frame)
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
    package required init?(coder: NSCoder) { fatalError() }

    package func show(_ panel: SidebarPanel, view: NSView) {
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

    package func clear() { content.subviews.forEach { $0.removeFromSuperview() } }

    package func setEnabled(_ enabled: Bool, for panel: SidebarPanel) {
        switcher.setEnabled(enabled, at: panel.rawValue)
    }

}

extension CommandID {
    package static let showExplorer = CommandID("showExplorer")
    package static let showSearch = CommandID("showSearch")
    package static let showSourceControl = CommandID("showSourceControl")
}
