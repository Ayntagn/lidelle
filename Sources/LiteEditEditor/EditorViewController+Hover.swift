import AppKit
import LiteEditCore
import LiteEditSyntax

extension EditorViewController {
    package var displayedHoverInfo: EditorHoverInfo? { symbolHover?.displayedInfo }
    package var hoverCardView: NSView? { symbolHover?.cardView }

    package func showHover(_ text: String, atUTF16Offset offset: Int) {
        guard !text.isEmpty else { return }
        showHover(.init(documentation: text), atUTF16Offset: offset)
    }

    package func showHover(_ info: EditorHoverInfo, atUTF16Offset offset: Int, symbolIcon: NSImage? = nil,
                           goTitle: String = "Go to Definition", peekTitle: String = "Peek",
                           onGoToDefinition: ((EditorHoverTarget) -> Void)? = nil,
                           onPeekDefinition: (([EditorHoverTarget], NSView) -> Void)? = nil) {
        let presentation = EditorHoverPresentation(info: info, icon: symbolIcon, goTitle: goTitle, peekTitle: peekTitle,
                                                  onGoToDefinition: onGoToDefinition, onPeekDefinition: onPeekDefinition)
        let hover = hoverInteraction()
        hover.dismiss()
        hover.present(presentation, at: offset, pointerRange: nil)
    }

    package func requestHoverDocumentation(atUTF16Offset offset: Int, emptyMessage: String) {
        hoverInteraction().requestManually(at: offset, emptyMessage: emptyMessage)
    }

    package func dismissHover() { symbolHover?.dismiss() }

    package func dismissHoverIfWindowResigned() { symbolHover?.windowResigned() }

    package func activateHoverAction(for event: NSEvent) -> Bool { symbolHover?.activateAction(for: event) == true }

    package func activateHoverDefinition(peek: Bool) -> Bool { symbolHover?.activateDefinition(peek: peek) == true }

    func dismissHoverOnEscape() -> Bool {
        guard let hover = symbolHover else { return false }
        let shown = hover.displayedInfo != nil
        hover.dismiss()
        return shown
    }

    func hoverPointerMoved(to offset: Int?) {
        guard onResolveSymbolHover != nil else { return }
        if offset == nil, symbolHover == nil { return }
        hoverInteraction().pointerMoved(to: offset)
    }

    private func hoverInteraction() -> SymbolHoverInteraction {
        if let symbolHover { return symbolHover }
        let interaction = SymbolHoverInteraction(editor: self)
        symbolHover = interaction
        return interaction
    }
}

@MainActor
final class SymbolHoverInteraction: NSObject, NSPopoverDelegate {
    private weak var editor: EditorViewController?
    private var popover: NSPopover?
    private var pointerRange: NSRange?
    private var displayedPointerRange: NSRange?
    private var pointerInCard = false
    private var manualRequest = false
    private var resolution: Task<Void, Never>?
    private var grace: Task<Void, Never>?
    private var keyMonitor: Any?
    private(set) var displayedInfo: EditorHoverInfo?
    var cardView: NSView? { popover?.contentViewController?.view }

    init(editor: EditorViewController) { self.editor = editor }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    func pointerMoved(to offset: Int?) {
        guard !manualRequest, displayedInfo == nil || displayedPointerRange != nil, let editor else { return }
        if let offset, let pointerRange, NSLocationInRange(offset, pointerRange) { return }
        let request = offset.flatMap { editor.makeHoverRequest(at: $0, isPassive: true) }
        let range = request?.reference?.range ?? offset.flatMap { editor.diagnosticHoverRange(at: $0) }
        if let range, range == displayedPointerRange {
            pointerInCard = false
            grace?.cancel()
            grace = nil
        }
        guard range != pointerRange else { return }
        pointerRange = range
        resolution?.cancel()
        resolution = nil
        scheduleGraceIfOutside()
        guard let range, let request, range != displayedPointerRange else { return }
        resolution = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(380)) }
            catch { return }
            guard let self, self.pointerRange == range, !self.pointerInCard else { return }
            await self.resolve(request, pointerRange: range)
        }
    }

    func requestManually(at offset: Int, emptyMessage: String) {
        dismiss()
        guard let request = editor?.makeHoverRequest(at: offset, isPassive: false) else { return }
        manualRequest = true
        resolution = Task { [weak self] in
            await self?.resolve(request, pointerRange: nil, emptyMessage: emptyMessage)
        }
    }

    private func resolve(_ request: EditorHoverRequest, pointerRange: NSRange?, emptyMessage: String? = nil) async {
        let result = await editor?.onResolveSymbolHover?(request)
        guard !Task.isCancelled, let editor, let current = editor.boundDocument,
              current.id == request.document.id, current.revision == request.document.revision,
              current.language == request.document.language, current.fileURL == request.document.fileURL,
              (editor.textView as? EditorTextView)?.isComposing == false,
              pointerRange == nil || self.pointerRange == pointerRange else { return }
        manualRequest = false
        resolution = nil
        if let result, !result.info.isEmpty {
            present(result, at: request.offset, pointerRange: pointerRange)
        } else if let emptyMessage {
            present(.init(info: .init(documentation: emptyMessage)), at: request.offset, pointerRange: nil)
        }
    }

    func present(_ presentation: EditorHoverPresentation, at offset: Int, pointerRange: NSRange?) {
        guard !presentation.info.isEmpty, let editor, let text = editor.textView as? EditorTextView,
              let window = text.window, !text.isComposing,
              let anchor = text.anchorRect(atUTF16Offset: offset, requiringViewportLayout: true),
              anchor.intersects(text.visibleRect), pointerRange == nil || editor.isExposed(anchor, in: text) else { return }
        editor.dismissInlinePrediction()
        closeDisplayed()
        let targets = presentation.info.definitionLocations
        let jump: (() -> Void)? = targets.first.flatMap { target in
            presentation.onGoToDefinition.map { callback in
                { [weak self] in self?.dismiss(); callback(target) }
            }
        }
        let peek: (() -> Void)? = targets.isEmpty ? nil : presentation.onPeekDefinition.map { callback in
            { [weak self, weak text] in
                self?.dismiss()
                if let text { callback(targets, text) }
            }
        }
        let card = SymbolHoverCard(presentation, language: editor.selectedLanguage ?? .plainText, jump: jump, peek: peek)
        card.onCancel = { [weak self] in self?.dismiss() }
        if pointerRange != nil {
            card.onPointerInside = { [weak self] in self?.cardPointerChanged(inside: $0) }
        }
        let controller = NSViewController()
        controller.view = card
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = card.frame.size
        popover.animates = false
        popover.behavior = pointerRange == nil ? .transient : .applicationDefined
        popover.delegate = self
        text.presentedPassiveHoverRange = pointerRange
        displayedPointerRange = pointerRange
        displayedInfo = presentation.info
        self.popover = popover
        popover.show(relativeTo: anchor, of: text, preferredEdge: .maxY)
        guard popover.isShown, text.window === window else { closeDisplayed(); return }
        if jump != nil || peek != nil {
            // The event can belong to the popover or to another editor sharing its source window.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.activateAction(for: event) == true ? nil : event
            }
        }
    }

    func activateAction(for event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window = event.window,
              window === editor?.textView.window || window === cardView?.window,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if let shortcut = DefinitionShortcut.allCases.first(where: { $0.matches(event) }) {
            return activateDefinition(peek: shortcut == .peek)
        }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty, event.keyCode == 36 || event.keyCode == 76,
              let card = cardView, let focused = window.firstResponder as? NSView,
              focused.isDescendant(of: card), !(focused is NSButton) else { return false }
        return activateDefinition(peek: false)
    }

    func activateDefinition(peek: Bool) -> Bool {
        guard let popover, popover.isShown, let card = cardView as? SymbolHoverCard,
              let text = editor?.textView as? EditorTextView, !text.isComposing,
              let window = text.window, window.attachedSheet == nil else { return false }
        return card.activateDefinition(peek: peek)
    }

    private func cardPointerChanged(inside: Bool) {
        guard displayedPointerRange != nil else { return }
        pointerInCard = inside
        if inside {
            resolution?.cancel()
            resolution = nil
            pointerRange = nil
            grace?.cancel()
            grace = nil
        } else {
            scheduleGraceIfOutside()
        }
    }

    private func scheduleGraceIfOutside() {
        guard let displayedPointerRange, pointerRange != displayedPointerRange, !pointerInCard, grace == nil else { return }
        grace = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) }
            catch { return }
            guard let self, !self.pointerInCard, self.pointerRange != displayedPointerRange else { return }
            self.closeDisplayed()
        }
    }

    func windowResigned() {
        Task { [weak self] in
            guard let self, let editor = self.editor, editor.view.window?.isKeyWindow != true else { return }
            if let cardWindow = self.cardView?.window, cardWindow.isKeyWindow { return }
            self.dismiss()
        }
    }

    func editorResignedFocus() {
        guard let popover else { dismiss(); return }
        // The popover can take focus when selecting docs or clicking a link.
        Task { [weak self, weak popover] in
            guard let self, let popover, self.popover === popover else { return }
            let view = popover.contentViewController?.view
            if self.pointerInCard || view?.window?.isKeyWindow == true { return }
            if let view, let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: view) { return }
            self.dismiss()
        }
    }

    func dismiss() {
        resolution?.cancel()
        resolution = nil
        manualRequest = false
        pointerRange = nil
        closeDisplayed()
    }

    private func closeDisplayed() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        grace?.cancel()
        grace = nil
        pointerInCard = false
        if displayedPointerRange != nil {
            (editor?.textView as? EditorTextView)?.presentedPassiveHoverRange = nil
        }
        displayedPointerRange = nil
        displayedInfo = nil
        let closing = popover
        popover = nil
        closing?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, popover === closed else { return }
        popover = nil
        closeDisplayed()
    }
}

package enum DefinitionShortcut: CaseIterable {
    case jump, peek

    package static let key = "j"
    package var modifiers: NSEvent.ModifierFlags { self == .peek ? [.option, .command] : [.control, .command] }
    package var display: String { self == .peek ? "⌥⌘J" : "⌃⌘J" }

    package func matches(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers?.lowercased() == Self.key &&
            event.modifierFlags.intersection([.command, .shift, .option, .control]) == modifiers
    }
}
