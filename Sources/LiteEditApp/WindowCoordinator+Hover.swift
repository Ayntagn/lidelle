import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditSyntax
import LiteEditWorkspaceUI

extension WindowCoordinator {
    func handleLanguageShortcut(_ event: NSEvent) -> Bool {
        guard window?.attachedSheet == nil else { return false }
        if activeEditor.activateHoverAction(for: event) { return true }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard event.keyCode == 53, flags == .option, editorHasFocus, commandEditor != nil else { return false }
        return commands.execute(.completeCode)
    }

    func installHoverCommand() {
        commands.register(.init(id: .hoverDocumentation, title: "Hover Documentation", shortcut: " ", category: "Language",
                                keywords: ["signature", "definition", "documentation"],
                                shortcutDisplay: shortcutDisplay(" ", modifiers: .option),
                                isEnabled: { [weak self] in self?.canShowHoverDocumentation == true })) { [weak self] in
            self?.showHoverDocumentation()
        }
    }

    var canShowHoverDocumentation: Bool { !isClosing && commandEditor != nil }

    func showHoverDocumentation(at offset: Int? = nil) {
        guard canShowHoverDocumentation else { return }
        let editor = activeEditor
        editor.requestHoverDocumentation(atUTF16Offset: offset ?? editor.selectedUTF16Range.location,
                                         emptyMessage: L10n.text("No documentation available."))
    }

    func configureHover(for pane: EditorPaneViewController) {
        pane.editor.onResolveSymbolHover = { [weak self, weak pane] request in
            guard let self, let pane, !self.isClosing, !pane.showingDiff, pane.mediaPreview == nil,
                  self.window?.attachedSheet == nil else { return nil }
            return await self.resolveHover(request, in: pane)
        }
    }

    private func resolveHover(_ request: EditorHoverRequest, in pane: EditorPaneViewController) async -> EditorHoverPresentation? {
        // Looking at a symbol never demands plugin activation or starts a server.
        let live = await languageSupport?.hoverIfReady(request)
        guard !Task.isCancelled else { return nil }
        var info = live ?? EditorHoverInfo()
        if let reference = request.reference, info.definitionLocations.isEmpty || info.signature == nil {
            var declarations = await pane.editor.localHoverDeclarations(for: request)
            if declarations.isEmpty, !Task.isCancelled {
                let resolver = localHoverResolver ?? LocalSymbolHoverResolver()
                localHoverResolver = resolver
                declarations = await resolver.otherDeclarations(for: reference, in: request.document,
                                                                 openDocuments: documents.documents,
                                                                 workspace: workspace.rootURL)
            }
            if let declaration = declarations.first {
                let sameTarget = info.definitionLocations.first.map { $0.url == declaration.url && $0.line == declaration.line } ?? true
                if sameTarget {
                    info.signature = info.signature ?? declaration.signature
                    info.symbolKind = info.symbolKind ?? declaration.kind
                    info.documentation = info.documentation ?? declaration.documentation
                }
                if info.definitionLocations.isEmpty {
                    info.definitionLocations = declarations.compactMap { declaration in
                        guard let url = declaration.url else { return nil }
                        return .init(url: url, utf16Range: declaration.range, line: declaration.line,
                                     preview: declaration.signature, navigationRange: declaration.navigationRange)
                    }
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        info.diagnostics = request.diagnostics
        if let target = info.definitionLocations.first {
            let name = workspace.relativePath(for: target.url) ?? target.url.lastPathComponent
            info.locationSummary = "\(name):\(target.line)"
        }
        guard !info.isEmpty else { return nil }

        let icon: NSImage? = info.symbolKind.flatMap { kind in
            let name: String
            switch kind {
            case .type: name = "cube"
            case .function, .method: name = "function"
            case .property, .variable, .constant: name = "textformat"
            default: name = "circle"
            }
            return WorkspaceIconBadge(symbol: name).image(size: 12)
        }
        let offset = request.offset
        let peek: (([EditorHoverTarget], NSView) -> Void)? = canShowReviewWindow ? { [weak self, weak editor = pane.editor] targets, source in
            guard let self else { return }
            let locations = targets.map {
                ReviewLocation(url: $0.url, range: $0.navigationRange, subtitle: $0.preview)
            }
            self.showReview(.source(locations, selected: 0, anchor: editor?.caretScreenRect(at: offset)), from: source)
        } : nil
        return .init(info: info, icon: icon, goTitle: L10n.text("Go to Definition"), peekTitle: L10n.text("Peek"),
                     onGoToDefinition: { [weak self, paneID = pane.id] target in
            guard let self else { return }
            self.focusPane(paneID, moveResponder: false)
            if let origin = self.displayedLocation { self.navigationHistory.updateCurrent(origin) }
            self.openLanguageLocation(.init(uri: FileDocumentURI.encode(target.url), range: target.navigationRange))
        }, onPeekDefinition: peek)
    }
}
