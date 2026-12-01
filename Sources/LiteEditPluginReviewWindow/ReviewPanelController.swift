import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
final class ReviewTitleStrip: NSView {
    var makeMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
}

@MainActor
class ReviewPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    weak var titleStrip: ReviewTitleStrip?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override var undoManager: UndoManager? { nil }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey?(event) == true { return }
        if (event.type == .leftMouseDown || event.type == .rightMouseDown), let titleStrip,
           titleStrip.bounds.contains(titleStrip.convert(event.locationInWindow, from: nil)),
           standardWindowButton(.closeButton).map({ $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }) != true {
            if event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
                if let menu = titleStrip.menu(for: event) {
                    NSMenu.popUpContextMenu(menu, with: event, for: titleStrip)
                    return
                }
            } else {
                performDrag(with: event)
                return
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
package final class ReviewPanelController: NSWindowController, NSWindowDelegate {
    private struct Visit {
        var locations: [ReviewLocation]
        var selected: Int

        var location: ReviewLocation {
            get { locations[selected] }
            set { locations[selected] = newValue }
        }
    }

    private weak var workspace: (any WorkspacePluginHost)?
    private weak var sourceResponder: NSResponder?
    private weak var sourceView: NSView?
    var onClose: ((ReviewPanelController) -> Void)?
    var onPinChange: ((ReviewPanelController) -> Void)?
    private var visits: [Visit] = []
    private var visitIndex = 0
    private var loadTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var currentDiff: ReviewDiffContent?
    private var viewer: DiffViewerViewController?
    private var editor: EditorViewController?
    private var firstLine = 1
    private var hasPlaced = false
    private var restoreOnClose = true
    private var closed = false
    private var backdropOpacity: Double?
    package private(set) var currentLiveDocumentID: DocumentID?

    private let rootController = NSViewController()
    private let root = AppearanceBackgroundView(frame: NSRect(origin: .zero, size: ReviewWindowGeometry.initialSize))
    private let titleStrip = ReviewTitleStrip()
    private let body = NSView()
    private var backdrop: NSVisualEffectView?
    private var scrim: AppearanceBackgroundView?
    private let title = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")

    package var panel: NSPanel { window as! NSPanel }
    package var isPinned: Bool { panel.level == .floating }
    package var historyCount: Int { visits.count }
    package var resultPosition: String {
        guard let visit = presentedVisit, visit.locations.count > 1 else { return "" }
        return L10n.format("%ld / %ld", visit.selected + 1, visit.locations.count)
    }
    package var visibleEditor: EditorViewController? { editor?.view.superview === body ? editor : nil }
    package var diffViewer: DiffViewerViewController? { viewer }

    private var presentedVisit: Visit? { viewer == nil && visits.indices.contains(visitIndex) ? visits[visitIndex] : nil }

    init(workspace: any WorkspacePluginHost) {
        self.workspace = workspace
        let window = ReviewPanel(contentRect: NSRect(origin: .zero, size: ReviewWindowGeometry.initialSize),
                                 styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        super.init(window: window)
        window.delegate = self
        window.hidesOnDeactivate = true
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .transient, .ignoresCycle]
        window.onKey = { [weak self] in self?.handleKey($0) == true }
        window.titleStrip = titleStrip
        buildUI()
        NotificationCenter.default.addObserver(self, selector: #selector(updateAppearance),
                                               name: ThemeManager.didChangeNotification, object: workspace.themeManager)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        rootController.view = root
        panel.contentViewController = rootController
        root.clipsToBounds = true
        body.clipsToBounds = true
        root.addSubview(titleStrip)
        root.addSubview(body)
        titleStrip.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        let stripHeight: CGFloat = 27
        NSLayoutConstraint.activate([
            titleStrip.topAnchor.constraint(equalTo: root.topAnchor),
            titleStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            titleStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            titleStrip.heightAnchor.constraint(equalToConstant: stripHeight),
            body.topAnchor.constraint(equalTo: titleStrip.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        title.alignment = .center
        title.lineBreakMode = .byTruncatingMiddle
        title.maximumNumberOfLines = 1
        titleStrip.addSubview(title)
        title.translatesAutoresizingMaskIntoConstraints = false
        let titleCenter = panel.standardWindowButton(.closeButton)?.centerYAnchor ?? titleStrip.centerYAnchor
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: titleStrip.leadingAnchor, constant: 36),
            title.trailingAnchor.constraint(equalTo: titleStrip.trailingAnchor, constant: -36),
            title.centerYAnchor.constraint(equalTo: titleCenter),
        ])
        titleStrip.makeMenu = { [weak self] in self?.titleMenu() }
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        status.setAccessibilityRole(.staticText)
        root.onAppearanceChange = { [weak self] in self?.refreshBackdrop() }
        updateAppearance()
    }

    private func install(_ view: NSView, in parent: NSView, below sibling: NSView? = nil) {
        if let sibling { parent.addSubview(view, positioned: .below, relativeTo: sibling) }
        else { parent.addSubview(view) }
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: parent.topAnchor), view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor), view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
        ])
    }

    func present(_ request: ReviewRequest, from source: NSView?, in owner: NSWindow) {
        guard !closed, applyTask == nil, panel.attachedSheet == nil else { return }
        if source?.window === owner || !panel.isKeyWindow {
            sourceView = source?.window === owner ? source : nil
            if let fieldEditor = owner.firstResponder as? NSTextView, fieldEditor.isFieldEditor {
                sourceResponder = fieldEditor.delegate as? NSResponder
            } else {
                sourceResponder = owner.firstResponder
            }
        }
        panel.appearance = owner.appearance
        if !hasPlaced {
            let callSite: NSRect?
            if case let .source(_, _, anchor) = request { callSite = anchor } else { callSite = nil }
            let anchor = callSite ?? source.flatMap { view in
                view.window.map { $0.convertToScreen(view.convert(view.visibleRect, to: nil)) }
            }.flatMap { $0.isEmpty ? nil : $0 } ?? owner.frame
            if let visible = FloatingPanelGeometry.visibleFrame(for: anchor, fallback: owner) {
                panel.minSize = ReviewWindowGeometry.minimum(in: visible)
                panel.setFrame(ReviewWindowGeometry.placement(anchor: anchor, visibleFrame: visible), display: false)
            } else {
                panel.minSize = ReviewWindowGeometry.minimumSize
                panel.setFrame(NSRect(origin: owner.frame.origin, size: ReviewWindowGeometry.initialSize), display: false)
            }
            hasPlaced = true
        }
        captureVisit()
        switch request {
        case let .source(locations, selected, _):
            if visitIndex + 1 < visits.count { visits.removeSubrange((visitIndex + 1)...) }
            visits.append(Visit(locations: locations, selected: selected))
            if visits.count > 32 { visits.removeFirst() }
            visitIndex = visits.count - 1
            loadVisit()
        case let .diff(title, _, load):
            showDiff(title: title, load: load)
        case let .text(title, contents):
            resetContent()
            // Command output is independent of the workspace's documents and review locations.
            visitIndex = -1
            visits.removeAll()
            panel.title = title
            showSource(Document(content: contents, language: .plainText),
                       location: ReviewLocation(url: nil), snapshotFirstLine: 1)
            refreshTitle()
        }
        panel.makeKeyAndOrderFront(nil)
        root.layoutSubtreeIfNeeded()
        visibleEditor?.focus()
    }

    private func captureVisit() {
        guard visits.indices.contains(visitIndex), let editor = visibleEditor, let document = editor.reviewDocument,
              let state = editor.viewportState(for: document.id) else { return }
        var location = visits[visitIndex].location
        if currentLiveDocumentID != nil {
            location.documentID = document.id
            location.url = document.fileURL
        }
        location.capture(state, in: document, firstLine: firstLine)
        visits[visitIndex].location = location
    }

    private func rebaseVisits(for document: Document, from revision: Int, through edits: [EditorTextEdit]) {
        let text = document.content as NSString
        var map: TextCoordinateMap?
        for visit in visits.indices {
            for target in visits[visit].locations.indices {
                var location = visits[visit].locations[target]
                guard location.documentID == document.id, location.revision == revision, var state = location.viewport else { continue }
                let coordinates = map ?? TextCoordinateMap(lspText: document.content)
                map = coordinates
                state.rebase(through: edits, in: text)
                location.url = document.fileURL
                location.capture(state, in: document, map: coordinates)
                visits[visit].locations[target] = location
            }
        }
    }

    private func liveDocument(for location: ReviewLocation) -> Document? {
        guard let documents = workspace?.documents else { return nil }
        let document = location.documentID.flatMap(documents.document(id:)) ?? location.url.flatMap { url in
            documents.documents.first { $0.fileURL.map(FileDocumentURI.canonicalURL) == FileDocumentURI.canonicalURL(url) }
        }
        guard let document, !document.isAssetPlaceholder else { return nil }
        return document.isContentLoaded ? document : try? documents.loadDocumentContent(id: document.id)
    }

    private func loadVisit() {
        resetContent()
        var location = visits[visitIndex].location
        let live = liveDocument(for: location)
        if location.range == nil, let live, let viewport = location.viewport, location.revision == live.revision {
            location.capture(viewport, in: live)
            visits[visitIndex].location = location
        }
        let line = min(max(0, location.range?.start.line ?? 0), Int.max - 1) + 1
        let name = (live?.fileURL ?? location.url)?.lastPathComponent ?? L10n.text("Untitled")
        panel.title = L10n.format("%@:%ld", name, line)
        refreshTitle()
        if let document = live {
            showSource(document, location: location)
            return
        }
        guard let url = location.url, workspace?.supportsTextLocation(at: url) == true else {
            showStatus(L10n.text("Review source is unavailable."))
            return
        }
        showStatus(L10n.text("Loading review source…"))
        let target = location
        let worker = Task.detached(priority: .userInitiated) { try ReviewSnapshot.load(url, targetLine: line - 1) }
        loadTask = Task { [weak self] in
            do {
                let snapshot = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                     onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self else { return }
                if let document = self.liveDocument(for: target) {
                    self.showSource(document, location: target)
                } else {
                    self.showSource(Document(fileURL: url, content: snapshot.text), location: target,
                                    snapshotFirstLine: snapshot.firstLine)
                }
            } catch {
                if !Task.isCancelled { self?.showStatus(L10n.text("Review source is unavailable.")) }
            }
        }
    }

    private func showSource(_ document: Document, location: ReviewLocation, snapshotFirstLine: Int? = nil) {
        guard let workspace else { return }
        status.removeFromSuperview()
        let editor = self.editor ?? workspace.activeEditor.makeBoundEditor()
        self.editor = editor
        editor.onExplicitDocumentEdit = { [weak self] document, revision, edits in
            self?.rebaseVisits(for: document, from: revision, through: edits)
        }
        editor.onPeekDefinitionClick = { [weak workspace, weak editor] offset in
            guard let workspace, let editor, workspace.canShowReviewWindow else { return false }
            workspace.peekReviewDefinition(in: editor, at: offset)
            return true
        }
        rootController.addChild(editor)
        install(editor.view, in: body)
        currentLiveDocumentID = snapshotFirstLine == nil ? document.id : nil
        firstLine = snapshotFirstLine ?? 1
        editor.bindReviewDocument(document, snapshot: snapshotFirstLine != nil, firstLine: firstLine)
        editor.setViewportState(location.resolvedViewport(in: document, firstLine: firstLine), for: document.id)
        if panel.isKeyWindow { editor.focus() }
    }

    private func showDiff(title: String, load: @escaping @MainActor () async throws -> ReviewDiffContent) {
        resetContent()
        let viewer = DiffViewerViewController()
        self.viewer = viewer
        viewer.embeddedInReviewWindow = true
        rootController.addChild(viewer)
        install(viewer.view, in: body)
        panel.title = title
        refreshTitle()
        viewer.setSelection(title: title, scope: L10n.text("Read-Only"), readOnly: true)
        loadTask = Task { [weak self, weak viewer] in
            do {
                let content = try await load()
                try Task.checkCancellation()
                guard let self, let viewer else { return }
                self.currentDiff = content
                viewer.show(sections: content.sections)
            } catch {
                if !Task.isCancelled { viewer?.showError(message: LocalizedIssue.message(error)) }
            }
        }
    }

    private func showStatus(_ message: String) {
        status.stringValue = message
        if status.superview == nil {
            body.addSubview(status)
            status.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                status.centerXAnchor.constraint(equalTo: body.centerXAnchor),
                status.centerYAnchor.constraint(equalTo: body.centerYAnchor),
                status.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, constant: -28),
            ])
        }
    }

    private func resetContent() {
        loadTask?.cancel()
        loadTask = nil
        viewer?.cancelRender()
        viewer?.view.removeFromSuperview()
        viewer?.removeFromParent()
        viewer = nil
        currentDiff = nil
        editor?.bindReviewDocument(nil)
        editor?.view.removeFromSuperview()
        editor?.removeFromParent()
        status.removeFromSuperview()
        currentLiveDocumentID = nil
        firstLine = 1
    }

    private func refreshTitle() {
        let text = NSMutableAttributedString(string: panel.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor,
        ])
        var accessible = [panel.title]
        func append(_ badge: String, accessibilityLabel: String? = nil) {
            text.append(NSAttributedString(string: " · " + badge, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            accessible.append(accessibilityLabel ?? badge)
        }
        if let visit = presentedVisit, visit.locations.count > 1 {
            let result = visit.selected + 1
            append("\(result)/\(visit.locations.count)", accessibilityLabel: L10n.format("Review result %ld of %ld", result, visit.locations.count))
        }
        if isPinned { append(L10n.text("Pinned")) }
        if visibleEditor?.isDocumentEditable == true { append(L10n.text("Editable")) }
        title.attributedStringValue = text
        title.toolTip = panel.title
        title.setAccessibilityLabel(accessible.joined(separator: ", "))
    }

    @objc private func updateAppearance() {
        panel.appearance = workspace?.window?.appearance
        refreshBackdrop()
    }

    private func refreshBackdrop() {
        guard let manager = workspace?.themeManager else { return }
        let appearance = root.effectiveAppearance
        let translucent = manager.usesTranslucentEditor
        if panel.isOpaque == translucent {
            panel.isOpaque = !translucent
            panel.invalidateShadow()
        }
        let fill = manager.palette(for: appearance).background
        panel.backgroundColor = translucent ? .clear : fill
        guard translucent else {
            backdrop?.removeFromSuperview()
            scrim?.removeFromSuperview()
            backdrop = nil
            scrim = nil
            return
        }
        if backdrop == nil {
            let backdrop = NSVisualEffectView()
            backdrop.material = .underWindowBackground
            backdrop.blendingMode = .behindWindow
            backdrop.state = .active
            let scrim = AppearanceBackgroundView(frame: .zero)
            self.backdrop = backdrop
            self.scrim = scrim
            install(scrim, in: root, below: titleStrip)
            install(backdrop, in: root, below: scrim)
        }
        let opacity = max(backdropOpacity ?? manager.effectiveScrimOpacity(for: appearance),
                          manager.minimumScrimOpacity(for: appearance))
        scrim?.fillColor = fill.withAlphaComponent(opacity)
    }

    @objc package func goBack() {
        guard canGoBack else { return }
        if viewer == nil { captureVisit(); visitIndex -= 1 }
        loadVisit()
    }

    @objc package func goForward() {
        guard canGoForward else { return }
        captureVisit()
        visitIndex += 1
        loadVisit()
    }

    @objc package func previousResult() { switchResult(by: -1) }
    @objc package func nextResult() { switchResult(by: 1) }

    private func switchResult(by delta: Int) {
        guard let visit = presentedVisit else { return }
        let target = visit.selected + delta
        guard visit.locations.indices.contains(target) else { return }
        captureVisit()
        visits[visitIndex].selected = target
        loadVisit()
    }

    @objc package func togglePin() {
        panel.level = isPinned ? .normal : .floating
        onPinChange?(self)
        refreshTitle()
    }

    @objc package func toggleLock() {
        guard let editor = visibleEditor else { return }
        guard currentLiveDocumentID != nil else {
            let alert = NSAlert()
            alert.messageText = L10n.text("Open in Main Pane to edit this file.")
            alert.addButton(withTitle: L10n.text("Open in Main Pane"))
            alert.addButton(withTitle: L10n.text("Cancel"))
            alert.beginSheetModal(for: panel) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.promoteLocation() }
            }
            return
        }
        editor.setReviewReadOnly(editor.isDocumentEditable)
        editor.focus()
        refreshTitle()
    }

    @objc package func promoteLocation() {
        guard canPromote, let workspace else { return }
        let location: ReviewLocation
        if let viewer, let content = currentDiff {
            guard let locationForFile = viewer.visibleFilePath.flatMap({ content.jumpLocations[$0] })
                    ?? content.sections.lazy.compactMap({ content.jumpLocations[$0.path] }).first else { return }
            location = locationForFile
        } else {
            visibleEditor?.finishMarkedText()
            captureVisit()
            location = visits[visitIndex].location
        }
        do {
            guard try workspace.promoteReviewLocation(location) else { return }
            dismiss(restoreFocus: false)
            workspace.window?.makeKeyAndOrderFront(nil)
            workspace.focusEditorResponder()
        } catch {
            LocalizedIssue.alert(error).beginSheetModal(for: panel, completionHandler: nil)
        }
    }

    @objc package func applyDiff() {
        guard let operation = currentDiff?.apply, applyTask == nil else { return }
        applyTask = Task { [weak self] in
            do {
                try await operation()
                try Task.checkCancellation()
                self?.dismiss(restoreFocus: true)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.applyTask = nil
                LocalizedIssue.alert(error).beginSheetModal(for: self.panel, completionHandler: nil)
            }
        }
    }

    private func titleMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (command, modifiers) in ReviewWindowModule.panelMenuCommands {
            switch command.id {
            case .promoteReviewWindow:
                let item = WorkspaceMenuItem(title: L10n.text(viewer == nil ? "Open in Main Pane" : "Jump to File")) { [weak self] in
                    self?.promoteLocation()
                }
                item.isEnabled = canPromote
                item.keyEquivalent = currentDiff?.apply == nil ? command.shortcut ?? "" : ""
                item.keyEquivalentModifierMask = modifiers
                menu.addItem(item)
            case .toggleReviewEditLock:
                if viewer == nil {
                    let label = visibleEditor?.isDocumentEditable == true ? "Read-Only" : "Quick Edit"
                    menu.addItem(titleMenuItem(command.id, label, key: command.shortcut ?? "", modifiers: modifiers))
                }
            case .pinReviewWindow:
                let label = isPinned ? "Unpin Review Window" : "Pin Always on Top"
                menu.addItem(titleMenuItem(command.id, label, key: command.shortcut ?? "", modifiers: modifiers))
            default: break
            }
        }
        if let viewer {
            if currentDiff?.apply != nil {
                let command = ReviewWindowModule.applyCommand
                menu.addItem(titleMenuItem(command.id, command.title, key: command.shortcut ?? "", modifiers: .command))
            }
            menu.addItem(WorkspaceMenuItem(title: L10n.text(viewer.isSideBySide ? "Show Unified Diff" : "Show Side-by-Side Diff")) { [weak viewer] in
                viewer?.toggleLayout()
            })
        }
        menu.addItem(.separator())
        menu.addItem(titleMenuItem(.goBack, "Review Back", key: "-", modifiers: .control))
        menu.addItem(titleMenuItem(.goForward, "Review Forward", key: "-", modifiers: [.control, .shift]))
        for command in ReviewWindowModule.resultCommands {
            menu.addItem(titleMenuItem(command.id, command.title, key: command.shortcut ?? "", modifiers: [.control, .command]))
        }
        if visibleEditor != nil {
            menu.addItem(titleMenuItem(.peekDefinition, "Peek Definition", key: DefinitionShortcut.key,
                                       modifiers: DefinitionShortcut.peek.modifiers))
        }
        menu.addItem(titleMenuItem(.closeTab, "Close Review Window", key: "w", modifiers: .command))
        if let manager = workspace?.themeManager, manager.surfaceMode == .translucentGlass {
            menu.addItem(.separator())
            let floor = manager.minimumScrimOpacity(for: root.effectiveAppearance)
            let item = NSMenuItem()
            let label = L10n.text("Review Backdrop Opacity")
            let slider = NSSlider(value: max(floor, backdropOpacity ?? manager.effectiveScrimOpacity(for: root.effectiveAppearance)),
                                  minValue: floor, maxValue: 1, target: self, action: #selector(changeOpacity(_:)))
            slider.isEnabled = manager.usesTranslucentEditor
            slider.setAccessibilityLabel(label)
            slider.toolTip = label
            slider.frame = NSRect(x: 10, y: 2, width: 180, height: 24)
            let caption = NSTextField(labelWithString: label)
            caption.frame = NSRect(x: 10, y: 27, width: 180, height: 18)
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 47))
            row.addSubview(slider)
            row.addSubview(caption)
            item.view = row
            menu.addItem(item)
        }
        return menu
    }

    private func titleMenuItem(_ command: CommandID, _ title: String, key: String, modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
        let item = WorkspaceMenuItem(title: L10n.text(title)) { [weak self] in self?.run(command) }
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = modifiers
        item.isEnabled = validate(command)
        return item
    }

    @objc private func changeOpacity(_ sender: NSSlider) {
        backdropOpacity = sender.doubleValue
        updateAppearance()
    }

    package func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !closed, panel.attachedSheet == nil,
              (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if visibleEditor?.activateHoverAction(for: event) == true { return true }
        if let zoom = EditorZoom(event: event) { return run(zoom.command) }
        if viewer?.handleNavigationKey(event) == true { return true }
        if DefinitionShortcut.peek.matches(event) { return run(.peekDefinition) }
        let command: CommandID
        switch (event.keyCode, flags) {
        case (53, []), (13, .command): command = .closeTab
        case (36, .command), (76, .command): command = currentDiff?.apply != nil ? .applyReviewDiff : .promoteReviewWindow
        case (14, .command), (37, [.option, .command]): command = .toggleReviewEditLock
        case (17, [.shift, .command]): command = .pinReviewWindow
        case (33, .command), (27, .control): command = .goBack
        case (30, .command), (27, [.control, .shift]): command = .goForward
        case (126, [.control, .command]), (126, .option):
            guard presentedVisit.map({ $0.locations.count > 1 }) == true else { return false }
            command = .previousReviewResult
        case (125, [.control, .command]), (125, .option):
            guard presentedVisit.map({ $0.locations.count > 1 }) == true else { return false }
            command = .nextReviewResult
        default: return false
        }
        run(command)
        return true
    }

    private var canGoBack: Bool { applyTask == nil && !visits.isEmpty && (viewer != nil || visitIndex > 0) }
    private var canGoForward: Bool { presentedVisit != nil && visitIndex + 1 < visits.count }
    private var canPromote: Bool {
        if let visit = presentedVisit { return visit.location.url != nil || currentLiveDocumentID != nil }
        return applyTask == nil && currentDiff?.jumpLocations.isEmpty == false
    }

    func validate(_ command: CommandID) -> Bool {
        guard !closed, panel.attachedSheet == nil else { return false }
        if EditorZoom(rawValue: command.rawValue) != nil { return visibleEditor != nil || viewer != nil }
        switch command {
        case .closeTab, .pinReviewWindow: return true
        case .promoteReviewWindow: return canPromote && currentDiff?.apply == nil
        case .applyReviewDiff: return applyTask == nil && currentDiff?.apply != nil
        case .goBack: return canGoBack
        case .goForward: return canGoForward
        case .previousReviewResult: return presentedVisit.map { $0.selected > 0 } ?? false
        case .nextReviewResult: return presentedVisit.map { $0.selected + 1 < $0.locations.count } ?? false
        case .toggleReviewEditLock, .peekDefinition: return visibleEditor != nil
        case .save, .saveAs: return visibleEditor?.isDocumentEditable == true
        case .formatDocument:
            guard let editor = visibleEditor else { return false }
            return workspace?.canFormatReviewDocument(in: editor) == true
        default: return allowsEditorCommand(command)
        }
    }

    @discardableResult
    func run(_ command: CommandID) -> Bool {
        guard validate(command) else { return false }
        if let zoom = EditorZoom(rawValue: command.rawValue), let settings = workspace?.settings {
            zoom.apply(to: settings)
            return true
        }
        switch command {
        case .closeTab:
            sourceResponder = nil
            sourceView = nil
            dismiss(restoreFocus: true)
        case .pinReviewWindow: togglePin()
        case .promoteReviewWindow: promoteLocation()
        case .applyReviewDiff: applyDiff()
        case .toggleReviewEditLock: toggleLock()
        case .goBack: goBack()
        case .goForward: goForward()
        case .previousReviewResult: previousResult()
        case .nextReviewResult: nextResult()
        case .peekDefinition:
            if let editor = visibleEditor, !editor.activateHoverDefinition(peek: true) {
                workspace?.peekReviewDefinition(in: editor, at: editor.navigationOffset)
            }
        case .save, .saveAs:
            if let editor = visibleEditor { workspace?.saveReviewDocument(in: editor, chooseLocation: command == .saveAs) }
        case .formatDocument:
            if let editor = visibleEditor { workspace?.formatReviewDocument(in: editor) }
        default: return false
        }
        return true
    }

    private func allowsEditorCommand(_ command: CommandID) -> Bool {
        guard let editor = visibleEditor else { return false }
        if command.rawValue.hasPrefix("editor.fold.") { return editor.aidEnabled(.codeFolding) }
        return EditorShortcuts.hasEditorKeyboardBinding(command) && editor.acceptsEditorCommands
    }

    package func windowDidChangeScreen(_ notification: Notification) {
        guard let screen = panel.screen else { return }
        panel.minSize = ReviewWindowGeometry.minimum(in: screen.visibleFrame)
        let frame = FloatingPanelGeometry.clamp(panel.frame, to: screen.visibleFrame)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    package func dismiss(restoreFocus: Bool) {
        restoreOnClose = restoreFocus
        if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
        panel.close()
    }

    package func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        let restore = restoreOnClose && (panel.isKeyWindow || NSApp.keyWindow == nil)
        applyTask?.cancel()
        applyTask = nil
        panel.makeFirstResponder(nil)
        resetContent()
        editor?.disposeBoundEditor()
        editor = nil
        visits.removeAll()
        onClose?(self)
        if restore, let workspace, !workspace.isClosing, let owner = workspace.window, owner.isVisible {
            owner.makeKeyAndOrderFront(nil)
            if let responder = sourceResponder as? NSView, responder.window === owner, !responder.isHiddenOrHasHiddenAncestor,
               owner.makeFirstResponder(responder) { return }
            if let sourceView, sourceView.window === owner, !sourceView.isHiddenOrHasHiddenAncestor,
               sourceView.acceptsFirstResponder, owner.makeFirstResponder(sourceView) { return }
            workspace.focusEditorResponder()
        }
    }
}
