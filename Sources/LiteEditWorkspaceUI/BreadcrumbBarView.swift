import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class BreadcrumbBarView: AppearanceBackgroundView, NSMenuDelegate {
    private enum Segment {
        case directory(URL)
        case file(URL)
        case context(String, String)

        var title: String {
            switch self {
            case let .directory(url), let .file(url): return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            case let .context(title, _): return title
            }
        }

        var icon: WorkspaceIconBadge {
            switch self {
            case .directory: return .folder
            case let .file(url): return workspaceFileIcon(url)
            case let .context(_, icon): return .init(symbol: icon)
            }
        }
    }

    private final class DirectoryMenu: NSMenu {
        let directory: URL

        init(directory: URL) {
            self.directory = directory
            super.init(title: directory.lastPathComponent)
            autoenablesItems = false
        }

        required init(coder: NSCoder) { fatalError() }
    }

    package var onOpenFile: ((URL) -> Void)?
    package var onNavigate: ((DocumentLocation) -> Void)?

    private let workspace: WorkspaceService
    private let trail = NSStackView()
    private var previewButton: NSButton?
    private var previewGap: NSLayoutConstraint?
    private var onPreviewTable: (() -> Void)?
    private let symbolTrail = NSStackView()
    private let symbolButton = NSButton(title: "", target: nil, action: nil)
    private var path: [Segment] = []
    private var documentID: DocumentID?
    private var fileURL: URL?
    private var symbolRevision: Int?
    private var coordinates: TextCoordinateMap?
    private var symbols: [DocumentSymbol] = []
    private var activeSymbol: DocumentSymbol?

    package var segmentTitles: [String] { path.map(\.title) + (activeSymbol.map { [$0.name] } ?? []) }

    package init(workspace: WorkspaceService) {
        self.workspace = workspace
        super.init(frame: .zero)
        wantsLayer = true
        fillColor = Theme.background

        trail.spacing = 3
        trail.alignment = .centerY
        trail.detachesHiddenViews = true
        symbolTrail.spacing = 3
        symbolTrail.alignment = .centerY
        symbolTrail.addArrangedSubview(chevron())
        configure(symbolButton, title: "", icon: .init(symbol: "function"))
        symbolTrail.addArrangedSubview(symbolButton)
        symbolTrail.isHidden = true

        let separator = NSBox()
        separator.boxType = .separator
        for child in [trail, separator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            trail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            trail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            trail.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package func showTablePreviewAction(_ action: (() -> Void)?) {
        onPreviewTable = action
        if action != nil, previewButton == nil {
            let button = NSButton(title: L10n.text("Preview Table"), target: self, action: #selector(previewTable))
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            let gap = trail.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8)
            previewGap = gap
            previewButton = button
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                button.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        previewButton?.isHidden = action == nil
        previewGap?.isActive = action != nil
    }

    @objc private func previewTable() { onPreviewTable?() }

    package func showDocument(_ document: Document?) {
        if documentID != document?.id || fileURL != document?.fileURL || symbolRevision != document?.revision {
            clearSymbols()
        }
        documentID = document?.id
        fileURL = document?.fileURL
        guard let document else { setPath([]); return }
        guard let url = document.fileURL?.standardizedFileURL else {
            setPath([.context(document.displayName, "doc.text")])
            return
        }
        var directory = url.deletingLastPathComponent()
        var parents: [Segment] = []
        if let relative = workspace.relativePath(for: url), let root = workspace.rootURL {
            for _ in relative.split(separator: "/") {
                parents.append(.directory(directory))
                if directory == root { break }
                directory.deleteLastPathComponent()
            }
        } else {
            parents = [.directory(directory)]
        }
        setPath(parents.reversed() + [.file(url)])
    }

    package func showDiff(_ title: String) {
        documentID = nil
        fileURL = nil
        clearSymbols()
        setPath([.context(L10n.text("Source Control"), "arrow.triangle.branch"), .context(title, "arrow.left.arrow.right")])
    }

    package func updateSymbols(_ symbols: [DocumentSymbol], for document: Document, offset: Int) {
        guard documentID == document.id, fileURL == document.fileURL, fileURL != nil else { return }
        activeSymbol = nil
        symbolTrail.isHidden = true
        self.symbols = symbols
        symbolRevision = document.revision
        coordinates = symbols.isEmpty ? nil : TextCoordinateMap(lspText: document.content)
        symbolButton.tag = path.count
        updateCursor(offset: offset)
    }

    package func clearSymbols() {
        symbols = []
        symbolRevision = nil
        coordinates = nil
        setActiveSymbol(nil)
    }

    package func updateCursor(offset: Int) {
        guard let position = coordinates?.exactPosition(atUTF16Offset: offset) else {
            setActiveSymbol(nil)
            return
        }
        let cursor = NavigationPosition(line: position.line, character: position.utf16Column)
        if let activeSymbol, activeSymbol.children?.isEmpty != false,
           activeSymbol.range.start <= cursor, cursor < activeSymbol.range.end { return }
        setActiveSymbol(documentSymbol(containing: cursor, in: symbols))
    }

    private func setActiveSymbol(_ symbol: DocumentSymbol?) {
        guard activeSymbol?.range != symbol?.range || activeSymbol?.name != symbol?.name
                || activeSymbol?.kind != symbol?.kind else { return }
        activeSymbol = symbol
        symbolTrail.isHidden = symbol == nil
        if let symbol {
            configure(symbolButton, title: symbol.name, icon: .init(symbol: documentSymbolIcon(symbol.kind)))
        }
    }

    private func setPath(_ segments: [Segment]) {
        path = segments
        trail.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, segment) in path.enumerated() {
            let part = NSStackView()
            part.spacing = 3
            part.alignment = .centerY
            if index > 0 { part.addArrangedSubview(chevron()) }
            switch segment {
            case .directory, .file:
                let button = NSButton(title: "", target: nil, action: nil)
                configure(button, title: segment.title, icon: segment.icon)
                button.tag = index
                part.addArrangedSubview(button)
            case .context:
                let label = NSTextField(labelWithString: segment.title)
                label.font = Theme.uiFontSmall
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingMiddle
                label.toolTip = segment.title
                let icon = NSImageView()
                segment.icon.apply(to: icon, size: 10)
                part.addArrangedSubview(icon)
                part.addArrangedSubview(label)
            }
            trail.addArrangedSubview(part)
            if index < path.count - 1 {
                trail.setVisibilityPriority(.init(Float(100 + min(index, 500))), for: part)
            }
        }
        trail.addArrangedSubview(symbolTrail)
        symbolButton.tag = path.count
    }

    private func configure(_ button: NSButton, title: String, icon: WorkspaceIconBadge) {
        button.title = title
        button.image = icon.image(size: 10, colored: true)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.bezelStyle = .inline
        button.font = Theme.uiFontSmall
        button.lineBreakMode = .byTruncatingMiddle
        button.toolTip = title
        button.contentTintColor = .secondaryLabelColor
        button.setAccessibilityLabel(title)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.target = self
        button.action = #selector(showMenu(_:))
    }

    private func chevron() -> NSImageView {
        let icon = NSImageView(image: image("chevron.right", size: 7))
        icon.contentTintColor = .tertiaryLabelColor
        icon.setAccessibilityElement(false)
        return icon
    }

    private func image(_ name: String, size: CGFloat = 10) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
    }

    package func menu(forSegment index: Int) -> NSMenu? {
        if index == path.count, activeSymbol != nil, let fileURL {
            let menu = NSMenu(title: "Document Symbols")
            menu.autoenablesItems = false
            addSymbols(symbols, uri: FileDocumentURI.encode(fileURL), depth: 0, to: menu)
            return menu
        }
        guard path.indices.contains(index) else { return nil }
        let directory: URL
        switch path[index] {
        case let .directory(url): directory = url
        case let .file(url): directory = url.deletingLastPathComponent()
        case .context: return nil
        }
        let menu = DirectoryMenu(directory: directory)
        menuNeedsUpdate(menu)
        return menu
    }

    package func menuNeedsUpdate(_ menu: NSMenu) {
        guard let directoryMenu = menu as? DirectoryMenu else { return }
        menu.removeAllItems()
        for entry in workspace.children(of: directoryMenu.directory, allowOutsideWorkspace: true) {
            let item = NSMenuItem(title: entry.url.lastPathComponent, action: nil, keyEquivalent: "")
            let badge = entry.isDirectory ? WorkspaceIconBadge.folder : workspaceFileIcon(entry.url)
            item.image = badge.image(size: 11, colored: true)
            if entry.isDirectory {
                let submenu = DirectoryMenu(directory: entry.url)
                let placeholder = NSMenuItem(title: L10n.text("Loading…"), action: nil, keyEquivalent: "")
                placeholder.isEnabled = false
                submenu.addItem(placeholder)
                submenu.delegate = self
                item.submenu = submenu
            } else {
                item.target = self
                item.action = #selector(openFile(_:))
                item.representedObject = entry.url
                item.state = entry.url.standardizedFileURL == fileURL?.standardizedFileURL ? .on : .off
            }
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: "No Files", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
    }

    private func addSymbols(_ symbols: [DocumentSymbol], uri: String, depth: Int, to menu: NSMenu) {
        for symbol in symbols {
            let item = NSMenuItem(title: symbol.name, action: #selector(navigate(_:)), keyEquivalent: "")
            item.target = self
            item.image = image(documentSymbolIcon(symbol.kind))
            item.indentationLevel = depth
            item.state = symbol.range == activeSymbol?.range && symbol.name == activeSymbol?.name ? .on : .off
            item.representedObject = DocumentLocation(uri: uri, range: symbol.selectionRange)
            menu.addItem(item)
            addSymbols(symbol.children ?? [], uri: uri, depth: depth + 1, to: menu)
        }
    }

    @objc private func showMenu(_ sender: NSButton) {
        menu(forSegment: sender.tag)?.popUp(positioning: nil, at: .zero, in: sender)
    }

    @objc private func openFile(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenFile?(url) }
    }

    @objc private func navigate(_ sender: NSMenuItem) {
        if let location = sender.representedObject as? DocumentLocation { onNavigate?(location) }
    }
}
