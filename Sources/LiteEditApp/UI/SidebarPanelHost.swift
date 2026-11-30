import AppKit
import LiteEditCore
import LiteEditEditor

enum SidebarPanel: Int, CaseIterable {
    case explorer, search, sourceControl, outline

    var id: PanelID {
        switch self {
        case .explorer: return PanelID("explorer")
        case .search: return PanelID("search")
        case .sourceControl: return PanelID("sourceControl")
        case .outline: return PanelID("outline")
        }
    }

    var command: CommandID {
        switch self {
        case .explorer: return .showExplorer
        case .search: return .showSearch
        case .sourceControl: return .showSourceControl
        case .outline: return .showOutline
        }
    }

    var title: String {
        switch self {
        case .explorer: return "Explorer"
        case .search: return "Project Search"
        case .sourceControl: return "Source Control"
        case .outline: return "Document Outline"
        }
    }

    var symbol: String {
        switch self {
        case .explorer: return "folder"
        case .search: return "magnifyingglass"
        case .sourceControl: return "arrow.triangle.branch"
        case .outline: return "list.bullet.indent"
        }
    }

    var module: ModuleID? {
        switch self {
        case .explorer: return nil
        case .search: return .search
        case .sourceControl: return .sourceControl
        case .outline: return .languageSupport
        }
    }

    var shortcut: String {
        switch self {
        case .explorer: return "E"
        case .search: return "F"
        case .sourceControl: return "G"
        case .outline: return "O"
        }
    }
}

@MainActor
final class SidebarPanelHost: NSView {
    var onSelect: ((SidebarPanel) -> Void)?
    private let content = NSView()
    private let switcher = NSSegmentedControl(
        images: SidebarPanel.allCases.map {
            NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title) ?? NSImage()
        },
        trackingMode: .selectOne, target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.sidebarBg.cgColor
        appearance = NSAppearance(named: .darkAqua)
        switcher.segmentStyle = .rounded
        switcher.controlSize = .small
        switcher.selectedSegment = SidebarPanel.explorer.rawValue
        switcher.target = self
        switcher.action = #selector(selectPanel)
        switcher.setAccessibilityLabel("Sidebar panel")
        for panel in SidebarPanel.allCases {
            switcher.setWidth(36, forSegment: panel.rawValue)
            switcher.setToolTip("\(panel.title) (⌘⇧\(panel.shortcut))", forSegment: panel.rawValue)
        }

        let divider = NSBox()
        divider.boxType = .separator
        for child in [switcher, divider, content] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            switcher.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            divider.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 7),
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
        switcher.selectedSegment = panel.rawValue
        guard view.superview !== content else { return }
        content.subviews.forEach { $0.removeFromSuperview() }
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
    }

    func setEnabled(_ enabled: Bool, for panel: SidebarPanel) {
        switcher.setEnabled(enabled, forSegment: panel.rawValue)
    }

    @objc private func selectPanel() {
        guard let panel = SidebarPanel(rawValue: switcher.selectedSegment) else { return }
        onSelect?(panel)
    }
}

extension CommandID {
    static let showExplorer = CommandID("showExplorer")
    static let showSearch = CommandID("showSearch")
    static let showSourceControl = CommandID("showSourceControl")
}
