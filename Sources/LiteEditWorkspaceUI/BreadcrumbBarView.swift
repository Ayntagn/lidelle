import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class BreadcrumbBarView: AppearanceBackgroundView, NSMenuDelegate {
    private final class SegmentView: NSView {
        private let icons: [NSImageView]
        private let caption: NSView

        init(icons: [NSImageView], caption: NSView) {
            self.icons = icons
            self.caption = caption
            super.init(frame: .zero)
            for view in (icons as [NSView]) + [caption] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        var preferredWidth: CGFloat {
            icons.reduce(caption.fittingSize.width) { $0 + $1.fittingSize.width + 3 }
        }

        override func layout() {
            super.layout()
            var x = bounds.minX
            for icon in icons {
                let size = icon.fittingSize
                icon.frame = NSRect(x: x, y: bounds.midY - size.height / 2,
                                    width: min(size.width, bounds.maxX - x), height: size.height)
                x = min(bounds.maxX, icon.frame.maxX + 3)
            }
            let height = min(bounds.height, caption.fittingSize.height)
            caption.frame = NSRect(x: x, y: bounds.midY - height / 2, width: bounds.maxX - x, height: height)
        }
    }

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
    private var previewButton: NSButton?
    private var onPreviewTable: (() -> Void)?
    private let symbolButton = NSButton(title: "", target: nil, action: nil)
    private lazy var symbolTrail = SegmentView(icons: [chevron()], caption: symbolButton)
    private var path: [Segment] = []
    private var pathViews: [SegmentView] = []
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
        clipsToBounds = true
        fillColor = Theme.background

        configure(symbolButton, title: "", icon: .init(symbol: "function"))
        symbolTrail.isHidden = true
        addSubview(symbolTrail)

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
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
            button.image = image("tablecells", size: 11)
            button.imagePosition = .noImage
            button.toolTip = button.title
            button.setAccessibilityLabel(button.title)
            addSubview(button)
            previewButton = button
        }
        previewButton?.isHidden = action == nil
        needsLayout = true
    }

    package override func layout() {
        super.layout()
        let inset = min(8, bounds.width / 2)
        var available = max(0, bounds.width - 2 * inset)
        if let previewButton, !previewButton.isHidden {
            let position: NSControl.ImagePosition = bounds.width < 200 ? .imageOnly : .noImage
            if previewButton.imagePosition != position { previewButton.imagePosition = position }
            let size = previewButton.fittingSize
            let width = min(size.width, available)
            let height = min(size.height, bounds.height)
            available = max(0, available - width - 8)
            previewButton.frame = NSRect(x: bounds.maxX - inset - width, y: bounds.midY - height / 2,
                                         width: width, height: height)
        }
        let fileWidth = min(available, pathViews.last?.preferredWidth ?? 0)
        available -= fileWidth
        let symbolWidth = symbolTrail.preferredWidth + 3
        let showSymbol = activeSymbol != nil && symbolWidth <= available
        if showSymbol { available -= symbolWidth }
        for ancestor in pathViews.dropLast().reversed() {
            let width = ancestor.preferredWidth + 3
            ancestor.isHidden = width > available
            if !ancestor.isHidden { available -= width }
        }
        var x = bounds.minX + inset
        for ancestor in pathViews.dropLast() where !ancestor.isHidden {
            let width = ancestor.preferredWidth
            ancestor.frame = NSRect(x: x, y: bounds.minY, width: width, height: bounds.height)
            x += width + 3
        }
        if let file = pathViews.last {
            file.frame = NSRect(x: x, y: bounds.minY, width: fileWidth, height: bounds.height)
            x = file.frame.maxX + 3
        }
        symbolTrail.isHidden = !showSymbol
        if showSymbol {
            symbolTrail.frame = NSRect(x: x, y: bounds.minY, width: symbolWidth - 3, height: bounds.height)
        }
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
        if let symbol {
            configure(symbolButton, title: symbol.name, icon: .init(symbol: documentSymbolIcon(symbol.kind)))
        }
        needsLayout = true
    }

    private func setPath(_ segments: [Segment]) {
        path = segments
        pathViews.forEach { $0.removeFromSuperview() }
        pathViews = path.enumerated().map { index, segment in
            var icons = index == 0 ? [] : [chevron()]
            let caption: NSView
            switch segment {
            case .directory, .file:
                let button = NSButton(title: "", target: nil, action: nil)
                configure(button, title: segment.title, icon: segment.icon)
                button.tag = index
                caption = button
            case .context:
                let label = NSTextField(labelWithString: segment.title)
                label.font = Theme.uiFontSmall
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingMiddle
                label.toolTip = segment.title
                let icon = NSImageView()
                segment.icon.apply(to: icon, size: 10)
                icons.append(icon)
                caption = label
            }
            let part = SegmentView(icons: icons, caption: caption)
            addSubview(part)
            return part
        }
        symbolButton.tag = path.count
        needsLayout = true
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
        guard let menu = menu(forSegment: sender.tag) else { return }
        if sender.tag == path.count - 1 {
            let hiddenAncestors = pathViews.indices.dropLast().filter { pathViews[$0].isHidden }
            let hiddenSegments = activeSymbol != nil && symbolTrail.isHidden
                ? Array(hiddenAncestors) + [path.count] : Array(hiddenAncestors)
            for index in hiddenSegments.reversed() {
                guard let submenu = self.menu(forSegment: index) else { continue }
                let item = NSMenuItem(title: index == path.count ? activeSymbol?.name ?? "" : path[index].title,
                                      action: nil, keyEquivalent: "")
                item.submenu = submenu
                menu.insertItem(item, at: 0)
            }
        }
        menu.popUp(positioning: nil, at: .zero, in: sender)
    }

    @objc private func openFile(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenFile?(url) }
    }

    @objc private func navigate(_ sender: NSMenuItem) {
        if let location = sender.representedObject as? DocumentLocation { onNavigate?(location) }
    }
}
