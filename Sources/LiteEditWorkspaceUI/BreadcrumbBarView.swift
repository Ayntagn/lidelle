import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class BreadcrumbBarView: AppearanceBackgroundView, NSMenuDelegate, NSViewToolTipOwner {
    private enum Segment: Equatable {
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

        var isAction: Bool {
            if case .context = self { return false }
            return true
        }
    }

    private struct Caption {
        let index: Int
        let title: String
        let icon: WorkspaceIconBadge
        let isAction: Bool
        let iconWidth: CGFloat
        let chevronWidth: CGFloat

        @MainActor var preferredWidth: CGFloat {
            chevronWidth + iconWidth + (isAction ? 7 : 8) + ChromeDrawing.textWidth(title, font: Theme.uiFontSmall)
        }
    }

    private struct PlacedCaption {
        let caption: Caption
        let frame: NSRect

        var actionFrame: NSRect {
            NSRect(x: frame.minX + caption.chevronWidth, y: frame.minY,
                   width: max(0, frame.width - caption.chevronWidth), height: frame.height)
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
    private var path: [Segment] = []
    private var documentID: DocumentID?
    private var fileURL: URL?
    private var documentLanguage: DocumentLanguage?
    private var documentRevision: Int?
    private var symbolRevision: Int?
    private var coordinates: TextCoordinateMap?
    private var symbols: [DocumentSymbol] = []
    private var activeSymbol: DocumentSymbol?

    private let chevron = WorkspaceIconBadge(symbol: "chevron.right", color: .tertiaryLabelColor)
    private var captions: [PlacedCaption] = []
    private var tracking: NSTrackingArea?
    private var hovered: Int?
    private var pressed: Int?
    private var keyboardFocus: Int?
    private var elements: [Int: ChromeAccessibilityElement]?

    package var segmentTitles: [String] { path.map(\.title) + (activeSymbol.map { [$0.name] } ?? []) }

    package init(workspace: WorkspaceService) {
        self.workspace = workspace
        super.init(frame: .zero)
        clipsToBounds = true
        fillColor = Theme.background
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override var wantsUpdateLayer: Bool { false }

    package func showTablePreviewAction(_ action: (() -> Void)?) {
        onPreviewTable = action
        if action != nil, previewButton == nil {
            let button = NSButton(title: L10n.text("Preview Table"), target: self, action: #selector(previewTable))
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.image = WorkspaceIconBadge(symbol: "tablecells").image(size: 11)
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

        let chevronSlot = (chevron.image(size: 7)?.size.width ?? 0) + 3
        let pathCaptions = path.enumerated().map { index, segment in
            Caption(index: index, title: segment.title, icon: segment.icon, isAction: segment.isAction,
                    iconWidth: segment.icon.image(size: 10)?.size.width ?? 0,
                    chevronWidth: index == 0 ? 0 : chevronSlot)
        }
        let fileWidth = min(available, pathCaptions.last?.preferredWidth ?? 0)
        available -= fileWidth
        let symbol = activeSymbol.map {
            let icon = WorkspaceIconBadge(symbol: documentSymbolIcon($0.kind))
            return Caption(index: path.count, title: $0.name, icon: icon, isAction: true,
                           iconWidth: icon.image(size: 10)?.size.width ?? 0, chevronWidth: chevronSlot)
        }
        let symbolWidth = symbol?.preferredWidth ?? 0
        let showsSymbol = symbol != nil && symbolWidth + 3 <= available
        if showsSymbol { available -= symbolWidth + 3 }

        var visibleAncestors: [(Caption, CGFloat)] = []
        for ancestor in pathCaptions.dropLast().reversed() {
            let width = ancestor.preferredWidth
            if width + 3 <= available {
                visibleAncestors.append((ancestor, width))
                available -= width + 3
            }
        }

        var placed: [PlacedCaption] = []
        var x = bounds.minX + inset
        func append(_ caption: Caption, width: CGFloat) {
            guard width > 0 else { return }
            placed.append(PlacedCaption(caption: caption, frame: NSRect(x: x, y: bounds.minY,
                                                                       width: width, height: bounds.height)))
            x += width + 3
        }
        for (ancestor, width) in visibleAncestors.reversed() { append(ancestor, width: width) }
        if let file = pathCaptions.last { append(file, width: fileWidth) }
        if let symbol, showsSymbol { append(symbol, width: symbolWidth) }

        captions = placed
        removeAllToolTips()
        for caption in captions { addToolTip(caption.actionFrame, owner: self, userData: nil) }
        updateAccessibility()
        needsDisplay = true
    }

    package override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for part in captions where dirtyRect.intersects(part.frame) {
                let frame = part.frame
                let caption = part.caption
                let action = part.actionFrame
                if caption.chevronWidth > 0 {
                    ChromeDrawing.drawIcon(chevron, size: 7, in: NSRect(x: frame.minX, y: frame.minY,
                        width: min(frame.width, caption.chevronWidth - 3), height: frame.height))
                }
                if hovered == caption.index, caption.isAction {
                    ChromeDrawing.drawHighlight(in: action.insetBy(dx: 0, dy: 3), pressed: pressed == caption.index)
                }
                if window?.firstResponder === self, focusedIndex == caption.index {
                    ChromeDrawing.drawFocus(in: action)
                }
                let iconWidth = min(action.width, caption.iconWidth)
                let icon = NSRect(x: action.minX, y: action.minY, width: iconWidth, height: action.height)
                ChromeDrawing.drawIcon(caption.icon, size: 10, in: icon)
                ChromeDrawing.drawText(caption.title, font: Theme.uiFontSmall,
                                       in: NSRect(x: icon.maxX + 5, y: action.minY,
                                                  width: max(0, action.maxX - icon.maxX - 6), height: action.height),
                                       middleTruncation: true)
            }
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 1).fill()
        }
    }

    @objc private func previewTable() { onPreviewTable?() }

    package func showDocument(_ document: Document?) {
        if documentID != document?.id || fileURL != document?.fileURL || documentLanguage != document?.language {
            clearSymbols()
        }
        documentID = document?.id
        fileURL = document?.fileURL
        documentLanguage = document?.language
        documentRevision = document?.revision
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
        documentLanguage = nil
        documentRevision = nil
        clearSymbols()
        setPath([.context(L10n.text("Source Control"), "arrow.triangle.branch"), .context(title, "arrow.left.arrow.right")])
    }

    package func updateSymbols(_ symbols: [DocumentSymbol], for document: Document, offset: Int) {
        guard documentID == document.id, fileURL == document.fileURL, fileURL != nil,
              document.revision == documentRevision else { return }
        self.symbols = symbols
        symbolRevision = document.revision
        coordinates = symbols.isEmpty ? nil : TextCoordinateMap(lspText: document.content)
        let cursor = coordinates?.exactPosition(atUTF16Offset: offset)
        let active = cursor.flatMap {
            documentSymbol(containing: NavigationPosition($0), in: symbols)
        }
        setActiveSymbol(active)
    }

    package func advanceDocumentRevision(id: DocumentID, revision: Int) {
        if documentID == id { documentRevision = revision }
    }

    package func clearSymbols() {
        symbols = []
        symbolRevision = nil
        coordinates = nil
        setActiveSymbol(nil)
    }

    package func updateCursor(offset: Int, localSymbols: (() -> [DocumentSymbol]?)? = nil) {
        guard let coordinates, symbolRevision == documentRevision else {
            if fileURL != nil, let local = localSymbols?() {
                self.coordinates = nil
                symbols = local
                symbolRevision = documentRevision
                setActiveSymbol(local.first)
            }
            return
        }
        guard let position = coordinates.exactPosition(atUTF16Offset: offset) else { setActiveSymbol(nil); return }
        let cursor = NavigationPosition(line: position.line, character: position.utf16Column)
        if let activeSymbol, activeSymbol.children?.isEmpty != false,
           activeSymbol.range.start <= cursor, cursor < activeSymbol.range.end { return }
        setActiveSymbol(documentSymbol(containing: cursor, in: symbols))
    }

    private func setActiveSymbol(_ symbol: DocumentSymbol?) {
        let appearanceChanged = activeSymbol?.name != symbol?.name || activeSymbol?.kind != symbol?.kind
        activeSymbol = symbol
        if appearanceChanged { needsLayout = true }
    }

    private func setPath(_ segments: [Segment]) {
        guard path != segments else { return }
        path = segments
        needsLayout = true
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
            item.image = WorkspaceIconBadge(symbol: documentSymbolIcon(symbol.kind)).image()
            item.indentationLevel = depth
            item.state = symbol.range == activeSymbol?.range && symbol.name == activeSymbol?.name ? .on : .off
            item.representedObject = DocumentLocation(uri: uri, range: symbol.selectionRange)
            menu.addItem(item)
            addSymbols(symbol.children ?? [], uri: uri, depth: depth + 1, to: menu)
        }
    }

    private func actionMenu(for index: Int) -> NSMenu? {
        guard let menu = menu(forSegment: index) else { return nil }
        if index == path.count - 1 {
            let visibleIndices = Set(captions.map { $0.caption.index })
            var hiddenSegments = path.indices.dropLast().filter { !visibleIndices.contains($0) }
            if activeSymbol != nil, !visibleIndices.contains(path.count) { hiddenSegments.append(path.count) }
            for hidden in hiddenSegments.reversed() {
                guard let submenu = self.menu(forSegment: hidden) else { continue }
                let item = NSMenuItem(title: hidden == path.count ? activeSymbol?.name ?? "" : path[hidden].title,
                                      action: nil, keyEquivalent: "")
                item.submenu = submenu
                menu.insertItem(item, at: 0)
            }
        }
        return menu
    }

    @discardableResult
    private func showMenu(for index: Int) -> Bool {
        guard let position = captions.first(where: { $0.caption.index == index && $0.caption.isAction }),
              let menu = actionMenu(for: index) else { return false }
        let anchor = NSPoint(x: position.actionFrame.minX, y: position.frame.midY - Theme.uiFontSmall.pointSize / 2)
        menu.popUp(positioning: nil, at: anchor, in: self)
        return true
    }

    private func caption(at point: NSPoint) -> PlacedCaption? {
        captions.first { $0.actionFrame.contains(point) }
    }

    private func action(at point: NSPoint) -> Int? {
        guard let caption = caption(at: point)?.caption, caption.isAction else { return nil }
        return caption.index
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    package override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    package override func mouseExited(with event: NSEvent) { hovered = nil; needsDisplay = true }

    package override func mouseMoved(with event: NSEvent) {
        let index = action(at: convert(event.locationInWindow, from: nil))
        if index != hovered { hovered = index; needsDisplay = true }
    }

    package override func mouseDown(with event: NSEvent) {
        pressed = action(at: convert(event.locationInWindow, from: nil))
        if pressed == nil { super.mouseDown(with: event) }
        else { needsDisplay = true }
    }

    package override func mouseUp(with event: NSEvent) {
        guard let pressed else { return }
        self.pressed = nil
        needsDisplay = true
        if pressed == action(at: convert(event.locationInWindow, from: nil)) { showMenu(for: pressed) }
    }

    package override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = action(at: convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        return actionMenu(for: index)
    }

    package func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                      userData data: UnsafeMutableRawPointer?) -> String {
        caption(at: point)?.caption.title ?? ""
    }

    private var focusedIndex: Int? {
        if let keyboardFocus, captions.contains(where: { $0.caption.index == keyboardFocus && $0.caption.isAction }) {
            return keyboardFocus
        }
        return captions.first(where: { $0.caption.isAction })?.caption.index
    }

    package override var acceptsFirstResponder: Bool { focusedIndex != nil }
    package override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    package override func resignFirstResponder() -> Bool { keyboardFocus = nil; needsDisplay = true; return true }

    package override func keyDown(with event: NSEvent) {
        guard let focusedIndex, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.specialKey {
        case .leftArrow, .rightArrow:
            let indices = captions.compactMap { $0.caption.isAction ? $0.caption.index : nil }
            if let index = indices.firstIndex(of: focusedIndex) {
                let next = index + (event.specialKey == .leftArrow ? -1 : 1)
                if indices.indices.contains(next) { setFocus(indices[next]) }
            }
        case .enter, .carriageReturn, .newline, .downArrow: showMenu(for: focusedIndex)
        case nil where event.charactersIgnoringModifiers == " ": showMenu(for: focusedIndex)
        default: super.keyDown(with: event)
        }
    }

    private func setFocus(_ index: Int) {
        keyboardFocus = index
        needsDisplay = true
        if let element = elements?[index] { NSAccessibility.post(element: element, notification: .focusedUIElementChanged) }
    }

    package override func accessibilityChildren() -> [Any]? {
        if elements == nil {
            elements = [:]
            updateAccessibility(notify: false)
        }
        var result: [Any] = captions.compactMap { elements?[$0.caption.index] }
        if let previewButton, !previewButton.isHidden { result.append(previewButton) }
        return result
    }

    private func updateAccessibility(notify: Bool = true) {
        guard let existing = elements else { return }
        elements = Dictionary(uniqueKeysWithValues: captions.map { part in
            let caption = part.caption
            let element = existing[caption.index] ?? makeElement(for: caption.index)
            element.setAccessibilityRole(caption.isAction ? .button : .staticText)
            element.setAccessibilityLabel(caption.title)
            element.frameInHost = part.actionFrame
            return (caption.index, element)
        })
        if notify { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    private func makeElement(for index: Int) -> ChromeAccessibilityElement {
        let element = ChromeAccessibilityElement(role: .button, host: self)
        element.press = { [weak self] in self?.showMenu(for: index) ?? false }
        element.showMenu = element.press
        element.hasFocus = { [weak self] in
            guard let self else { return false }
            return self.window?.firstResponder === self && self.focusedIndex == index
        }
        element.takeFocus = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
            self.setFocus(index)
        }
        return element
    }
    @objc private func openFile(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenFile?(url) }
    }

    @objc private func navigate(_ sender: NSMenuItem) {
        if let location = sender.representedObject as? DocumentLocation { onNavigate?(location) }
    }
}
