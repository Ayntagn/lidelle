import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
private final class ReviewPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    weak var dragHeader: NSView?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override var undoManager: UndoManager? { nil }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true,
           onKey?(event) == true { return }
        if event.type == .leftMouseDown, let header = dragHeader, let parent = header.superview {
            let point = header.convert(event.locationInWindow, from: nil)
            if header.bounds.contains(point) {
                var hit = header.hitTest(parent.convert(event.locationInWindow, from: nil))
                while let view = hit, view !== header {
                    if view is NSControl || view is NSTextView { break }
                    hit = view.superview
                }
                if hit === header || hit == nil {
                    performDrag(with: event)
                    return
                }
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
    private let root = NSView(frame: NSRect(origin: .zero, size: ReviewWindowGeometry.initialSize))
    private let header = GlassSurfaceView(material: .headerView, cornerRadius: 0)
    private let body = NSView()
    private let backdrop = NSVisualEffectView()
    private let scrim = AppearanceBackgroundView(fillColor: .windowBackgroundColor)
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let results = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let back = NSButton()
    private let forward = NSButton()
    private let previous = NSButton()
    private let next = NSButton()
    private let lock = NSButton()
    private let pin = NSButton()
    private let promote = NSButton()
    private let apply = NSButton()
    private let overflow = NSButton()

    package var panel: NSPanel { window as! NSPanel }
    package var isPinned: Bool { panel.level == .floating }
    package var historyCount: Int { visits.count }
    package var resultPosition: String { results.stringValue }
    package var visibleEditor: EditorViewController? { editor?.view.superview === body ? editor : nil }
    package var diffViewer: DiffViewerViewController? { viewer }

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
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .transient, .ignoresCycle]
        window.onKey = { [weak self] in self?.handleKey($0) == true }
        window.dragHeader = header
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
        header.clipsToBounds = true
        body.clipsToBounds = true
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        install(backdrop, in: root)
        install(scrim, in: root)
        root.addSubview(header)
        root.addSubview(body)
        header.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 27),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            body.topAnchor.constraint(equalTo: header.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        configure(back, "chevron.backward", "Review Back", #selector(goBack))
        configure(forward, "chevron.forward", "Review Forward", #selector(goForward))
        configure(previous, "arrow.up", "Previous Review Result", #selector(previousResult))
        configure(next, "arrow.down", "Next Review Result", #selector(nextResult))
        previous.toolTip = L10n.text("Previous Review Result") + " (⌃⌘↑)"
        next.toolTip = L10n.text("Next Review Result") + " (⌃⌘↓)"
        configure(lock, "lock", "Read-Only", #selector(toggleLock))
        configure(pin, "pin", "Pin Always on Top", #selector(togglePin))
        configure(promote, "arrow.up.right.square", "Open in Main Pane", #selector(promoteLocation))
        configure(apply, "checkmark", "Apply", #selector(applyDiff))
        configure(overflow, "ellipsis.circle", "Review Options", #selector(showOptions))

        title.font = .systemFont(ofSize: 12, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        results.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        subtitle.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        icon.imageScaling = .scaleProportionallyDown
        let controls = NSStackView(views: [back, forward, icon, title, subtitle, previous, results, next,
                                           lock, pin, promote, apply, overflow])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 3
        controls.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        controls.detachesHiddenViews = true
        install(controls, in: header.contentView)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 17),
            icon.heightAnchor.constraint(equalToConstant: 17),
        ])
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        status.setAccessibilityRole(.staticText)
        scrim.onAppearanceChange = { [weak self] in self?.refreshBackdrop() }
        updateAppearance()
    }

    private func configure(_ button: NSButton, _ symbol: String, _ title: String, _ action: Selector) {
        button.bezelStyle = .inline
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        update(button, symbol, title)
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    private func update(_ button: NSButton, _ symbol: String, _ title: String) {
        let label = L10n.text(title)
        button.title = label
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    private func install(_ view: NSView, in parent: NSView) {
        parent.addSubview(view)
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
            let screens = NSScreen.screens
            if let index = ReviewWindowGeometry.screenIndex(for: anchor, screens: screens.map(\.frame)) {
                let screen = screens[index]
                let visible = screen.visibleFrame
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
        case let .diff(title, subtitle, load):
            showDiff(title: title, subtitle: subtitle, load: load)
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
        let name = location.url?.lastPathComponent ?? L10n.text("Untitled")
        let badge = location.url.map(workspaceFileIcon)
        setTitle(L10n.format("%@:%ld", name, line), subtitle: location.subtitle,
                 image: badge?.image() ?? NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil))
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
                    self.showSource(Document(fileURL: url, content: snapshot.text), location: target, snapshot: snapshot)
                }
            } catch {
                if !Task.isCancelled { self?.showStatus(L10n.text("Review source is unavailable.")) }
            }
        }
    }

    private func showSource(_ document: Document, location: ReviewLocation, snapshot: ReviewSnapshot? = nil) {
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
        currentLiveDocumentID = snapshot == nil ? document.id : nil
        firstLine = snapshot?.firstLine ?? 1
        editor.bindReviewDocument(document, snapshot: snapshot != nil, firstLine: firstLine)
        editor.setViewportState(location.resolvedViewport(in: document, firstLine: firstLine), for: document.id)
        if snapshot?.isExcerpt == true { setSubtitle(location.subtitle ?? L10n.text("File Excerpt")) }
        if panel.isKeyWindow { editor.focus() }
        refreshControls()
    }

    private func showDiff(title: String, subtitle: String?, load: @escaping @MainActor () async throws -> ReviewDiffContent) {
        resetContent()
        let viewer = DiffViewerViewController()
        self.viewer = viewer
        viewer.embeddedInReviewWindow = true
        rootController.addChild(viewer)
        install(viewer.view, in: body)
        setTitle(title, subtitle: subtitle, image: NSImage(systemSymbolName: "doc.text.magnifyingglass", accessibilityDescription: nil))
        viewer.setSelection(title: title, scope: L10n.text("Read-Only"), readOnly: true)
        loadTask = Task { [weak self, weak viewer] in
            do {
                let content = try await load()
                try Task.checkCancellation()
                guard let self, let viewer else { return }
                self.currentDiff = content
                viewer.show(sections: content.sections)
                self.refreshControls()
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

    private func setTitle(_ text: String, subtitle detail: String?, image: NSImage?) {
        panel.title = text
        icon.image = image
        title.stringValue = text
        setSubtitle(detail)
    }

    private func setSubtitle(_ detail: String?) {
        subtitle.stringValue = detail ?? ""
        let full = [title.stringValue, detail].compactMap { $0 }.joined(separator: " · ")
        title.toolTip = full
        subtitle.toolTip = full
        title.setAccessibilityLabel(full)
        refreshControls()
    }

    private func refreshControls() {
        let source = viewer == nil && visits.indices.contains(visitIndex)
        let position = source ? visits[visitIndex].selected : 0
        let count = source ? visits[visitIndex].locations.count : 0
        back.isEnabled = (viewer != nil && !visits.isEmpty || visitIndex > 0) && applyTask == nil
        forward.isEnabled = source && visitIndex + 1 < visits.count
        previous.isHidden = count < 2
        next.isHidden = count < 2
        results.isHidden = count < 2
        previous.isEnabled = position > 0
        next.isEnabled = position + 1 < count
        results.stringValue = count > 1 ? L10n.format("%ld / %ld", position + 1, count) : ""
        results.setAccessibilityLabel(L10n.format("Review result %ld of %ld", position + 1, count))
        subtitle.isHidden = subtitle.stringValue.isEmpty || panel.frame.width < 555
        lock.isHidden = !source
        lock.isEnabled = visibleEditor != nil
        let editing = visibleEditor?.isDocumentEditable == true
        update(lock, editing ? "lock.open" : "lock", editing ? "Quick Edit" : "Read-Only")
        lock.setAccessibilityValue(L10n.text(editing ? "Quick Edit" : "Read-Only"))
        update(pin, isPinned ? "pin.fill" : "pin", isPinned ? "Unpin Review Window" : "Pin Always on Top")
        pin.toolTip = pin.title + " (⇧⌘T)"
        pin.setAccessibilityValue(isPinned)
        promote.isEnabled = source ? visits[visitIndex].location.url != nil || currentLiveDocumentID != nil
            : currentDiff?.jumpLocations.isEmpty == false && applyTask == nil
        update(promote, "arrow.up.right.square", source ? "Open in Main Pane" : "Jump to File")
        apply.isHidden = currentDiff?.apply == nil
        apply.isEnabled = applyTask == nil
    }

    @objc private func updateAppearance() {
        guard let manager = workspace?.themeManager else { return }
        panel.appearance = workspace?.window?.appearance
        header.surfaceMode = manager.surfaceMode
        refreshBackdrop()
    }

    private func refreshBackdrop() {
        guard let manager = workspace?.themeManager else { return }
        let appearance = root.effectiveAppearance
        let opacity = manager.usesTranslucentEditor
            ? max(backdropOpacity ?? manager.effectiveScrimOpacity(for: appearance), manager.minimumScrimOpacity(for: appearance))
            : 1
        if panel.isOpaque == manager.usesTranslucentEditor {
            panel.isOpaque = !manager.usesTranslucentEditor
            panel.invalidateShadow()
        }
        panel.backgroundColor = panel.isOpaque ? manager.palette(for: appearance).background : .clear
        backdrop.isHidden = !manager.usesTranslucentEditor
        scrim.fillColor = manager.palette(for: appearance).background.withAlphaComponent(opacity)
    }

    @objc package func goBack() {
        guard back.isEnabled else { return }
        if viewer == nil { captureVisit(); visitIndex -= 1 }
        loadVisit()
    }

    @objc package func goForward() {
        guard forward.isEnabled else { return }
        captureVisit()
        visitIndex += 1
        loadVisit()
    }

    @objc package func previousResult() { switchResult(by: -1) }
    @objc package func nextResult() { switchResult(by: 1) }

    private func switchResult(by delta: Int) {
        guard viewer == nil, visits.indices.contains(visitIndex) else { return }
        let target = visits[visitIndex].selected + delta
        guard visits[visitIndex].locations.indices.contains(target) else { return }
        captureVisit()
        visits[visitIndex].selected = target
        loadVisit()
    }

    @objc package func togglePin() {
        panel.level = isPinned ? .normal : .floating
        onPinChange?(self)
        refreshControls()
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
        refreshControls()
    }

    @objc package func promoteLocation() {
        guard promote.isEnabled, let workspace else { return }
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
                self.refreshControls()
                LocalizedIssue.alert(error).beginSheetModal(for: self.panel, completionHandler: nil)
            }
        }
        refreshControls()
    }

    @objc private func showOptions() {
        let menu = NSMenu()
        if subtitle.isHidden, !subtitle.stringValue.isEmpty {
            menu.addItem(NSMenuItem(title: subtitle.stringValue, action: nil, keyEquivalent: ""))
        }
        if let manager = workspace?.themeManager, manager.surfaceMode == .translucentGlass {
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
        let pinItem = NSMenuItem(title: pin.title, action: #selector(togglePin), keyEquivalent: "")
        pinItem.target = self
        menu.addItem(pinItem)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: overflow.bounds.height), in: overflow)
    }

    @objc private func changeOpacity(_ sender: NSSlider) {
        backdropOpacity = sender.doubleValue
        updateAppearance()
    }

    package func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard panel.attachedSheet == nil, (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        switch (event.keyCode, flags) {
        case (53, []), (13, .command): dismiss(restoreFocus: true)
        case (17, [.shift, .command]): togglePin()
        case (111, .option):
            if let editor = visibleEditor { workspace?.peekReviewDefinition(in: editor, at: editor.navigationOffset) }
        case (126, [.control, .command]) where !previous.isHidden: previousResult()
        case (125, [.control, .command]) where !next.isHidden: nextResult()
        default: return false
        }
        return true
    }

    func allowsEditorCommand(_ command: CommandID) -> Bool {
        guard let editor = visibleEditor else { return false }
        if command.rawValue.hasPrefix("editor.fold.") { return editor.aidEnabled(.codeFolding) }
        return EditorShortcuts.hasEditorKeyboardBinding(command) && editor.acceptsEditorCommands
    }

    package func windowDidResize(_ notification: Notification) { refreshControls() }

    package func windowDidChangeScreen(_ notification: Notification) {
        guard let screen = panel.screen else { return }
        panel.minSize = ReviewWindowGeometry.minimum(in: screen.visibleFrame)
        let frame = ReviewWindowGeometry.clamp(panel.frame, to: screen.visibleFrame)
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
