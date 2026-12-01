import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
import UniformTypeIdentifiers

@MainActor
package final class WorkspaceMediaPlugin: MediaPreviewPlugin {
    package let id = ModuleID.mediaPreview.rawValue
    private weak var window: (any WorkspacePluginHost)?
    private weak var host: (any PluginHost)?
    private let media = MediaPreviewModule()
    private var markdown: MarkdownPreviewModule?
    private var assets: [DocumentID: MediaAsset] = [:]

    private init(window: (any WorkspacePluginHost)?) { self.window = window }

    nonisolated package static func route(_ url: URL) -> PreviewFileRoute? {
        guard let kind = MediaKind.classify(url) else { return nil }
        return PreviewFileRoute(editable: kind.hasEditableSource, isTable: kind.tableDelimiter != nil)
    }

    package static func descriptor(for window: any WorkspacePluginHost) -> PluginDescriptor {
        PluginDescriptor(id: ModuleID.mediaPreview.rawValue, title: "Media & Preview",
            summary: "Preview images, PDFs, Markdown, and tables, and format JSON.",
            keywords: ["image", "SVG", "PDF", "CSV", "Markdown", "JSON"],
            menuCommands: [StructuredDataCommands.pretty, StructuredDataCommands.minify, StructuredDataCommands.table],
            triggers: [.pane(.editorPane), .command(.toggleMarkdownPreview), .command(.openSVGSource),
                       .command(.openSVGPreview), .uniformType(UTType.image.identifier), .uniformType(UTType.svg.identifier),
                       .uniformType(UTType.pdf.identifier), .uniformType(UTType.commaSeparatedText.identifier),
                       .uniformType(UTType.tabSeparatedText.identifier)],
            commandAvailability: { [weak window] command in
                guard let window else { return false }
                if command == .previewTable {
                    return !window.showingDiff && !window.showsMediaPreview &&
                        window.documents.activeDocument?.fileURL.flatMap(Self.route)?.isTable == true
                }
                return window.canSaveCurrentDocument && window.documents.activeDocument?.language == .json
            }, commandDispatch: { [weak window] in window?.runStructuredDataCommand($0) }) { [weak window] in
            WorkspaceMediaPlugin(window: window)
        }
    }

    package func activate(in host: any PluginHost) async throws {
        guard window != nil else { throw CancellationError() }
        self.host = host
        host.subscribe { [weak self] event in self?.handle(event) }
    }

    package func deactivate() async {
        markdown?.deactivate()
        markdown = nil
        media.deactivate()
        assets.removeAll()
        if let window {
            for pane in window.panes.values { pane.breadcrumbs.showTablePreviewAction(nil) }
            window.updateActiveStatusLanguage()
        }
        host = nil
    }

    private var preview: MediaPreviewController? { window?.focusedPane.mediaPreview as? MediaPreviewController }
    private var kind: MediaKind? {
        guard let window, !window.showingDiff, let url = window.documents.activeDocument?.fileURL else { return nil }
        return MediaKind.classify(url)
    }
    package var canZoom: Bool { preview.map { $0.asset.kind.tableDelimiter == nil } ?? false }
    package var canSearch: Bool { preview?.asset.kind == .pdf }
    package var canToggleSVGSource: Bool { kind == .svg }
    package var canToggleTableSource: Bool { kind?.tableDelimiter != nil }
    package var statusLabel: String? {
        switch kind {
        case .raster: return L10n.text("Image")
        case .svg: return "SVG"
        case .pdf: return "PDF"
        case .csv: return "CSV"
        case .tsv: return "TSV"
        case nil: return nil
        }
    }

    package func focus() { preview?.focus() }
    package func focusSearch() { preview?.focusSearch() }
    package func zoom(_ zoom: MediaZoom) { preview?.zoom(zoom) }
    package func releaseTransientMemory() { media.clearRasterCache() }

    package func copyState(from original: EditorTabID, to copy: EditorTabID) {
        media.copyState(from: original, to: copy)
    }
    package func restore(_ states: [EditorTabID: SessionMediaViewState]) { media.restore(states) }
    package func snapshot() -> [EditorTabID: SessionMediaViewState] { media.snapshot() }

    package func reconcile(focus: Bool = false) {
        guard host?.isValid == true, let window, !window.isClosing else { return }
        let layout = window.editorLayout
        let documents = window.documents
        for pane in layout.allPanes {
            guard let tab = pane.activeTab, let document = documents.document(id: tab.documentID),
                  let url = document.fileURL, assets[document.id]?.url != url,
                  let kind = MediaKind.classify(url) else { continue }
            assets[document.id] = MediaAsset(url: url, kind: kind,
                sourceRevision: kind.hasEditableSource && document.isModified ? document.revision : nil)
            if !document.isAssetPlaceholder, media.snapshot()[tab.id] == nil {
                media.setSource(true, tab: tab.id)
            }
        }
        media.reconcile(layout, panes: window.panes,
            asset: { assets[$0] },
            loadSource: { (try? documents.openAssetSource(id: $0)) != nil },
            dirtySource: { [self] id in
                guard let document = documents.document(id: id), document.isModified,
                      assets[id]?.kind.hasEditableSource == true else { return nil }
                return document.content
            }, onViewportChange: { [weak window] in window?.scheduleSessionSave() }) { [weak self] pane, tab in
                self?.selectTabSource(pane: pane, tab: tab)
            }
        for pane in window.panes.values {
            let tab = layout.pane(id: pane.id)?.activeTab
            let canPreview = !pane.showingDiff && pane.mediaPreview == nil &&
                tab.flatMap { assets[$0.documentID]?.kind.tableDelimiter } != nil
            let paneID = pane.id
            pane.breadcrumbs.showTablePreviewAction(canPreview ? { [weak self, weak window] in
                guard let tab, let window else { return }
                window.focusPane(paneID, moveResponder: false)
                guard window.editorLayout.focusedPane.activeTab?.id == tab.id else { return }
                self?.toggleTableSource(showSource: false)
            } : nil)
        }
        window.updateActiveStatusLanguage()
        window.refreshInlineBlame(line: nil, force: false)
        if focus { window.focusEditorResponder() }
    }

    package func refreshTableAssets(matching includes: (URL) -> Bool) {
        var changed = false
        for (id, previous) in assets where previous.kind.tableDelimiter != nil && includes(previous.url) {
            let current = MediaAsset(url: previous.url, kind: previous.kind, sourceRevision: previous.sourceRevision)
            if previous != current {
                assets[id] = current
                changed = true
            }
        }
        if changed { reconcile() }
    }

    private func selectTabSource(pane: PaneID, tab: EditorTabID) {
        guard let window else { return }
        window.focusPane(pane, moveResponder: false)
        guard window.editorLayout.focusedPane.activeTab?.id == tab else { return }
        toggleMediaSource(showSource: true)
    }

    package func openSource(for tab: EditorTab) throws {
        guard let window else { return }
        try window.documents.openAssetSource(id: tab.documentID)
        media.setSource(true, tab: tab.id)
        reconcile(focus: true)
        window.scheduleSessionSave()
        window.refreshCommands()
    }

    package func toggleSVGSource(showSource: Bool) {
        if canToggleSVGSource { toggleMediaSource(showSource: showSource) }
    }

    package func toggleTableSource(showSource: Bool) {
        if canToggleTableSource { toggleMediaSource(showSource: showSource) }
    }

    private func toggleMediaSource(showSource: Bool) {
        guard let window, !window.showingDiff, let tab = window.editorLayout.focusedPane.activeTab,
              let kind, kind.hasEditableSource else { return }
        if showSource {
            do { try openSource(for: tab) }
            catch { if let sheet = window.window { LocalizedIssue.alert(error).beginSheetModal(for: sheet) } }
        } else {
            window.activeEditor.finishMarkedText()
            if let document = window.documents.document(id: tab.documentID), let url = document.fileURL {
                assets[tab.documentID] = MediaAsset(url: url, kind: kind,
                    sourceRevision: document.isModified ? document.revision : nil)
            }
            media.setSource(false, tab: tab.id)
            window.hideFindBar()
            reconcile(focus: true)
            window.scheduleSessionSave()
            window.refreshCommands()
        }
    }

    package func toggleMarkdownPreview() async throws {
        guard let host, let window, host.isValid, window.settings.isEnabled(.markdownPreview),
              !window.showingDiff, window.documents.activeDocument?.language == .markdown else { return }
        let id = window.editorLayout.focusedPaneID
        let revision = window.documents.activeDocument.map(PluginDocumentRevision.init)
        if markdown == nil {
            let module = MarkdownPreviewModule(themeManager: window.themeManager) { [weak window] id, preview in
                guard let window, let pane = window.panes[id] else { return }
                let hadFocus = pane.previewContains(window.window?.firstResponder as? NSView)
                pane.setMarkdownPreview(preview)
                if hadFocus, !pane.showingDiff { pane.editor.focus() }
            }
            try await module.activate(context: host.moduleContext)
            guard host.isValid, window.settings.isEnabled(.markdownPreview) else { module.deactivate(); return }
            markdown = module
        }
        guard window.editorLayout.focusedPaneID == id,
              window.documents.activeDocument.map(PluginDocumentRevision.init) == revision else { return }
        markdown?.togglePreview(in: id)
    }

    package func formatJSON(minify: Bool) -> Task<Void, Never>? {
        guard let host, host.isValid, let window, window.canSaveCurrentDocument,
              window.window?.attachedSheet == nil else { return nil }
        let editor = window.activeEditor
        editor.finishMarkedText()
        guard let document = window.documents.activeDocument, document.language == .json else { return nil }
        let style: JSONFormatter.Style = minify ? .minify : .prettyPrint(indent: editor.indentUnit,
            lineEnding: document.editorConfig?.endOfLine?.text ?? "\n")
        let name = minify ? StructuredDataCommands.minify.title : StructuredDataCommands.pretty.title
        return window.applyFormatting(to: document, in: editor, named: name) {
            let work = Task.detached(priority: .userInitiated) {
                let output = try JSONFormatter.format(document.content, style: style)
                return EditorTextEdit.difference(from: document.content as NSString, to: output as NSString)
                    .map { [$0] } ?? []
            }
            let edits = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            return host.withCurrentRevisions([PluginDocumentRevision(document)]) { edits } ?? []
        }
    }

    private func handle(_ event: EditorEvent) {
        guard let window else { return }
        switch event {
        case let .documentClosed(id): assets.removeValue(forKey: id)
        case let .documentContentChanged(id, _):
            if let asset = assets[id], asset.kind.hasEditableSource, let document = window.documents.document(id: id),
               !document.isAssetPlaceholder, document.isModified || asset.sourceRevision != nil {
                assets[id] = MediaAsset(url: asset.url, kind: asset.kind,
                    sourceRevision: document.isModified ? document.revision : nil)
                media.scheduleRefresh(for: asset) { [weak self] in self?.reconcile() }
            }
        case let .documentSaved(id, _, _):
            guard let url = window.documents.document(id: id)?.fileURL else { return }
            let kind = MediaKind.classify(url)
            assets[id] = kind.map { MediaAsset(url: url, kind: $0) }
            for tab in window.editorLayout.allPanes.flatMap(\.tabs) where tab.documentID == id {
                media.setSource(true, tab: tab.id)
            }
            reconcile()
        case let .documentFileURLChanged(id):
            guard assets[id] != nil, let document = window.documents.document(id: id),
                  let url = document.fileURL else { return }
            assets[id] = MediaKind.classify(url).map { kind in
                MediaAsset(url: url, kind: kind, sourceRevision: kind.hasEditableSource && document.isModified ? document.revision : nil)
            }
            reconcile()
        case .repositoryCheckout, .repositoryWorktreeChanged: refreshTableAssets { _ in true }
        case .moduleSettingsChanged(.enabled(.markdownPreview, false)):
            markdown?.deactivate()
            markdown = nil
        default: break
        }
    }
}
