import AppKit
import LiteEditCore
import LiteEditSyntax

package protocol EditorViewControllerDelegate: AnyObject {
    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int)
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

package struct EditorTextSettings: Equatable {
    package var wrapsLines: Bool
    package var usesTabs: Bool
    package var tabWidth: Int
    package var indentWidth: Int

    package init(wrapsLines: Bool = true, usesTabs: Bool = false, tabWidth: Int = 4, indentWidth: Int = 4) {
        self.wrapsLines = wrapsLines
        self.usesTabs = usesTabs
        self.tabWidth = min(16, max(1, tabWidth))
        self.indentWidth = min(16, max(1, indentWidth))
    }
}

package final class EditorViewController: NSViewController, NSTextViewDelegate, NSTextStorageDelegate {
    package weak var delegate: EditorViewControllerDelegate?
    package var onDefinitionClick: ((Int) -> Void)?

    private(set) var scrollView: NSScrollView!
    private(set) var textView: NSTextView!
    private var lineNumbers: LineNumberView?
    private let syntax = SyntaxService()
    private var renderer = DecorationRenderer()
    private let surface = EditorSurface()
    private let documents: DocumentStore
    private var boundDocumentID: DocumentID?
    private var boundRevision = 0
    private var documentTextSettings: [DocumentID: EditorTextSettings] = [:]
    package private(set) var textSettings = EditorTextSettings()
    package var selectedLanguage: DocumentLanguage? { documents.activeDocument?.language }
    private let events: EventBus
    private var subscription: EventBus.Token?
    private var restoreWorkItem: DispatchWorkItem?
    var multiEditCursors: [NSRange] = []

    private static let fullHighlightThreshold = 100_000
    private var highlightWorkItem: DispatchWorkItem?
    private var scrollHighlightItem: DispatchWorkItem?

    private var suppressTextChange = false
    private var suppressAutoIndent = false
    private var pendingEditRevision: Int?
    private var storageEdit: SyntaxEdit?
    private var hasStorageEdit = false

    private struct RevisionDecorations<Value> {
        let revision: Int
        let values: [Value]
    }
    private var diagnostics: [DocumentID: RevisionDecorations<EditorDiagnostic>] = [:]
    private var inlayHints: [DocumentID: RevisionDecorations<EditorInlayHint>] = [:]
    private var displaysDiagnostics = false
    private var displaysInlayHints = false
    private var hoverPopover: NSPopover?

    package init(documents: DocumentStore, events: EventBus) {
        self.documents = documents
        self.events = events
        super.init(nibName: nil, bundle: nil)
        subscription = events.subscribe { [weak self] event in self?.handle(event) }
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    deinit {
        guard let subscription else { return }
        Task { @MainActor [events] in events.unsubscribe(subscription) }
    }

    package func focus() {
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: - View lifecycle

    package override func loadView() {
        let wrapper = FlippedView()

        scrollView = EditorTextView.scrollableTextView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = Theme.background
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        textView = scrollView.documentView as? NSTextView
        // Force TextKit 1 so layout manager APIs work reliably
        _ = textView.layoutManager

        textView.isEditable = false
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.usesFindBar = false
        textView.backgroundColor = Theme.background
        textView.insertionPointColor = Theme.cursor
        textView.selectedTextAttributes = [
            .backgroundColor: Theme.selection,
            .foregroundColor: Theme.foreground,
        ]
        textView.font = Theme.editorFont
        textView.textColor = Theme.foreground
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.delegate = self
        (textView as? EditorTextView)?.definitionClick = { [weak self] offset in
            guard let self, self.boundDocument?.language == .go, let action = self.onDefinitionClick else {
                return false
            }
            action(offset)
            return true
        }
        (textView as? EditorTextView)?.indentWithSpaces = { [weak self] in
            guard let self, !self.textSettings.usesTabs, self.textView.isEditable else { return false }
            self.textView.insertText(self.indentUnit, replacementRange: self.textView.selectedRange())
            return true
        }
        configureTextView()

        lineNumbers = LineNumberView(textView: textView) { [weak self] offset in
            self?.coordinates().uiPosition(atUTF16Offset: offset).line ?? 1
        }
        lineNumbers?.onDiagnosticClick = { [weak self] line in self?.showDiagnostics(on: line) }

        wrapper.addSubview(lineNumbers!)
        wrapper.addSubview(scrollView)
        NSLayoutConstraint.activate([
            lineNumbers!.topAnchor.constraint(equalTo: wrapper.topAnchor),
            lineNumbers!.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            lineNumbers!.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: wrapper.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: lineNumbers!.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )

        view = wrapper
        presentActiveDocument()
    }

    package override func viewDidAppear() {
        super.viewDidAppear()
        DispatchQueue.main.async { [weak self] in
            self?.focus()
        }
    }

    @objc private func boundsChanged(_ n: Notification) {
        lineNumbers?.needsDisplay = true
        scheduleScrollHighlight()
    }

    private func scheduleScrollHighlight() {
        scrollHighlightItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.highlightVisible()
        }
        scrollHighlightItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: item)
    }

    package func setTextSettings(_ settings: EditorTextSettings) {
        guard let id = boundDocumentID, settings != textSettings else { return }
        textSettings = settings
        documentTextSettings[id] = settings
        configureTextView()
        if let paragraph = textView.defaultParagraphStyle { surface.applyParagraphStyle(paragraph, to: id) }
        lineNumbers?.needsDisplay = true
        (textView as? EditorTextView)?.invalidateCurrentLine()
    }

    var indentUnit: String {
        textSettings.usesTabs ? "\t" : String(repeating: " ", count: textSettings.indentWidth)
    }

    private func configureTextView() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = " ".size(withAttributes: [.font: Theme.editorFont]).width
            * CGFloat(textSettings.tabWidth)
        paragraph.lineBreakMode = .byWordWrapping
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: Theme.editorFont, .foregroundColor: Theme.foreground, .paragraphStyle: paragraph,
        ]

        guard let container = textView.textContainer else { return }
        let wraps = textSettings.wrapsLines
        textView.isHorizontallyResizable = !wraps
        scrollView.hasHorizontalScroller = !wraps
        textView.autoresizingMask = wraps ? [.width] : []
        if wraps { textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height)) }
        container.widthTracksTextView = wraps
        let width = wraps ? max(1, scrollView.contentSize.width - 2 * textView.textContainerInset.width) : CGFloat.greatestFiniteMagnitude
        if container.containerSize.width != width {
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        if wraps, scrollView.contentView.bounds.minX != 0 {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.contentView.bounds.minY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: - Document

    private func handle(_ event: EditorEvent) {
        switch event {
        case .activeDocumentChanged:
            if isViewLoaded { presentActiveDocument() }

        case let .documentClosed(id):
            syntax.invalidate(id)
            surface.remove(id)
            diagnostics[id] = nil
            inlayHints[id] = nil
            documentTextSettings[id] = nil

        case let .documentContentChanged(id, revision):
            guard let document = documents.document(id: id), document.revision == revision else { return }
            if diagnostics[id]?.revision != revision { diagnostics[id] = nil }
            if inlayHints[id]?.revision != revision { inlayHints[id] = nil }
            guard id == boundDocumentID else {
                syntax.invalidate(id)
                return
            }
            hoverPopover?.close()
            if pendingEditRevision == revision {
                boundRevision = revision
                surface.trackEdit(id: id, revision: revision)
                refreshLanguageDecorations(for: document)
            } else if isViewLoaded {
                presentActiveDocument()
            }

        case let .documentSaved(id, _, true), let .documentLanguageChanged(id):
            syntax.invalidate(id)
            surface.resetSyntax(for: id)
            diagnostics[id] = nil
            inlayHints[id] = nil
            guard id == boundDocumentID, let document = documents.document(id: id) else { return }
            refreshLanguageDecorations(for: document)
            updateSyntax(for: document)
            rehighlightAll()

        default:
            break
        }
    }

    private func presentActiveDocument() {
        let document = documents.activeDocument
        guard document?.id != boundDocumentID || document?.revision != boundRevision else { return }

        captureViewport()
        hoverPopover?.close()
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        highlightWorkItem?.cancel()
        scrollHighlightItem?.cancel()
        suppressTextChange = true
        storageEdit = nil
        hasStorageEdit = false
        exitMultiEdit()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        boundDocumentID = document?.id
        boundRevision = document?.revision ?? 0
        let settings = document.flatMap { documentTextSettings[$0.id] } ?? EditorTextSettings()
        if settings != textSettings {
            textSettings = settings
            configureTextView()
        }
        let paragraph = textView.defaultParagraphStyle ?? .default
        let storage = document.map { surface.storage(for: $0, paragraph: paragraph) } ?? NSTextStorage()
        textView.textStorage?.delegate = nil
        textView.layoutManager?.replaceTextStorage(storage)
        storage.delegate = self
        textView.isEditable = document != nil
        refreshLanguageDecorations(for: document)
        if let document { updateSyntax(for: document) }
        suppressTextChange = false
        lineNumbers?.needsDisplay = true
        scheduleViewportRestore()
        deferredHighlightVisible()
    }

    package func captureViewport() {
        guard restoreWorkItem == nil, let id = boundDocumentID, documents.document(id: id) != nil else { return }
        surface.captureViewport(for: id, textView: textView, scrollView: scrollView)
    }

    package func caretOffset(for id: DocumentID) -> Int {
        surface.caretOffset(for: id)
    }

    package func setCaretOffset(_ offset: Int, for id: DocumentID) {
        surface.setCaretOffset(offset, for: id)
        if id == boundDocumentID { scheduleViewportRestore() }
    }

    private func scheduleViewportRestore() {
        restoreWorkItem?.cancel()
        guard let id = boundDocumentID else { return }
        let revision = boundRevision
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreWorkItem = nil
            guard self.boundDocumentID == id, self.boundRevision == revision else { return }
            self.surface.restoreViewport(for: id, textView: self.textView, scrollView: self.scrollView)
            self.emitCursor()
        }
        restoreWorkItem = item
        DispatchQueue.main.async(execute: item)
    }

    package func undoManager(for view: NSTextView) -> UndoManager? {
        boundDocumentID.map { surface.undoManager(for: $0) }
    }

    /// Deferred to next run-loop so the scroll view geometry is settled
    /// after replaceTextStorage.  For small files the full document is
    /// highlighted; large files get viewport-only (scroll handles the rest).
    private func deferredHighlightVisible() {
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.rehighlightAll()
        }
        highlightWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: item)
    }

    /// Highlights the visible range plus a buffer for smooth scrolling.
    private func highlightVisible() {
        guard let document = boundDocument, let storage = textView.textStorage,
              let range = bufferedViewport(length: storage.length) else { return }
        renderSyntax(for: document, in: storage, range: range)
    }

    private func bufferedViewport(length: Int) -> NSRange? {
        let visible = visibleCharacterRange()
        guard visible.length > 0 else { return nil }
        let buffer = 3000
        let start = max(0, visible.location - buffer)
        let end = min(length, NSMaxRange(visible) + buffer)
        return NSRange(location: start, length: end - start)
    }

    private func visibleCharacterRange() -> NSRange {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else {
            return NSRange(location: 0, length: textView.textStorage?.length ?? 0)
        }
        let origin = textView.textContainerOrigin
        let visibleRect = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        return lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
    }

    private func rehighlightAll() {
        guard let document = boundDocument, let storage = textView.textStorage,
              let range = highlightTarget(length: storage.length) else { return }
        renderSyntax(for: document, in: storage, range: range)
    }

    private var boundDocument: Document? {
        guard let id = boundDocumentID, let document = documents.document(id: id),
              document.revision == boundRevision else { return nil }
        return document
    }

    private func highlightTarget(length: Int) -> NSRange? {
        guard length > 0 else { return nil }
        return length <= Self.fullHighlightThreshold
            ? NSRange(location: 0, length: length) : bufferedViewport(length: length)
    }

    private func renderSyntax(for document: Document, in storage: NSTextStorage, range: NSRange) {
        let batch = syntax.highlights(for: document, in: range)
        guard batch.range.length > 0 else { return }
        renderer.render(in: storage, highlights: batch)
    }

    @discardableResult
    private func updateSyntax(for document: Document, edit: SyntaxEdit? = nil) -> NSRange? {
        syntax.update(document, edit: edit) { [weak self] damage in
            self?.treeSitterReady(for: document, damage: damage)
        }
    }

    private func treeSitterReady(for document: Document, damage: [NSRange]) {
        guard isPresenting(document), let storage = textView.textStorage else {
            syntax.acknowledgeTreeSitterHighlights(for: document)
            return
        }
        let ranges = visibleDamage(damage, in: storage)
        guard !ranges.isEmpty else {
            syntax.acknowledgeTreeSitterHighlights(for: document)
            return
        }
        syntax.prepareTreeSitterHighlights(for: document, ranges: ranges) { [weak self] batches in
            guard let self else { return }
            if self.isPresenting(document), let storage = self.textView.textStorage,
               let viewport = self.lineAlignedHighlightTarget(in: storage) {
                for batch in batches { self.renderer.render(in: storage, highlights: batch, within: viewport) }
            }
            self.syntax.acknowledgeTreeSitterHighlights(for: document)
        }
    }

    private func isPresenting(_ document: Document) -> Bool {
        boundDocumentID == document.id && boundRevision == document.revision
            && boundDocument?.language == document.language
    }

    private func visibleDamage(_ damage: [NSRange], in storage: NSTextStorage) -> [NSRange] {
        guard let viewport = lineAlignedHighlightTarget(in: storage) else { return [] }
        let text = storage.string as NSString
        let ranges = damage.filter {
            $0.location >= 0 && $0.location <= text.length && $0.length >= 0 && $0.length <= text.length - $0.location
        }.map { text.lineRange(for: $0) }
            .map { NSIntersectionRange(viewport, $0) }
            .filter { $0.length > 0 }
            .sorted { $0.location < $1.location }
        var merged: [NSRange] = []
        for range in ranges {
            if let last = merged.last, NSMaxRange(last) >= range.location {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func lineAlignedHighlightTarget(in storage: NSTextStorage) -> NSRange? {
        highlightTarget(length: storage.length).map { (storage.string as NSString).lineRange(for: $0) }
    }

    package func setSemanticTokens(
        _ tokens: [SemanticTokenSpan], for id: DocumentID, revision: Int, language: DocumentLanguage
    ) {
        guard let document = documents.document(id: id), document.revision == revision, document.language == language,
              let damage = syntax.setSemanticTokens(tokens, for: document), isPresenting(document),
              let storage = textView.textStorage else { return }
        for range in visibleDamage([damage], in: storage) {
            renderSyntax(for: document, in: storage, range: range)
        }
    }

    package func setDecorationProvider(_ provider: (any EditorDecorationProvider)?, for layer: EditorDecorationLayer) {
        renderer.setProvider(provider, for: layer)
        if isViewLoaded { rehighlightAll() }
    }

    // MARK: - Language intelligence

    package var selectedUTF16Range: NSRange {
        textView?.selectedRange() ?? NSRange(location: 0, length: 0)
    }

    package var navigationOffset: Int {
        if restoreWorkItem != nil, let id = boundDocumentID { return surface.caretOffset(for: id) }
        return selectedUTF16Range.location
    }

    @discardableResult
    package func selectUTF16Range(_ range: NSRange) -> Bool {
        guard let textView, let length = textView.textStorage?.length, range.fitsUTF16(in: length) else {
            return false
        }
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        exitMultiEdit()
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        focus()
        return true
    }

    package func restoreNavigationOffset(_ offset: Int) {
        guard let storage = textView.textStorage else { return }
        let offset = TextCoordinateMap.clampToCharacterBoundary(offset, in: storage.string as NSString)
        selectUTF16Range(NSRange(location: offset, length: 0))
    }

    package func setDiagnostics(_ diagnostics: [EditorDiagnostic], for id: DocumentID, revision: Int) {
        guard let document = documents.document(id: id), document.revision == revision else { return }
        let length = document.content.utf16.count
        let values = diagnostics.filter { $0.range.fitsUTF16(in: length) }
        self.diagnostics[id] = values.isEmpty ? nil : RevisionDecorations(revision: revision, values: values)
        if isPresenting(document) { displayDiagnostics(values) }
    }

    package func setBlameAnnotations(_ labels: [Int: String], visible: Bool, onSelect: ((Int) -> Void)? = nil) {
        lineNumbers?.blameLabels = labels
        lineNumbers?.showsBlame = visible
        lineNumbers?.onBlameClick = onSelect
    }

    package func setInlayHints(_ hints: [EditorInlayHint], for id: DocumentID, revision: Int) {
        guard let document = documents.document(id: id), document.revision == revision else { return }
        let length = document.content.utf16.count
        let values = hints.filter { (0...length).contains($0.utf16Offset) && !$0.label.isEmpty }
        inlayHints[id] = values.isEmpty ? nil : RevisionDecorations(revision: revision, values: values)
        if isPresenting(document) { displayInlayHints(values) }
    }

    private func refreshLanguageDecorations(for document: Document?) {
        let id = document?.id
        displayDiagnostics(id.flatMap { diagnostics[$0]?.values } ?? [])
        displayInlayHints(id.flatMap { inlayHints[$0]?.values } ?? [])
    }

    private func displayDiagnostics(_ values: [EditorDiagnostic]) {
        guard displaysDiagnostics || !values.isEmpty, let storage = textView.textStorage else { return }
        renderer.renderDiagnostics(values, in: storage, replacingExisting: displaysDiagnostics)
        displaysDiagnostics = !values.isEmpty
        var severities: [Int: EditorDiagnostic.Severity] = [:]
        for diagnostic in values {
            let line = coordinates().uiPosition(atUTF16Offset: diagnostic.range.location).line
            if diagnostic.severity.rawValue < (severities[line]?.rawValue ?? Int.max) {
                severities[line] = diagnostic.severity
            }
        }
        lineNumbers?.diagnosticSeverities = severities
    }

    private func displayInlayHints(_ values: [EditorInlayHint]) {
        guard displaysInlayHints || !values.isEmpty else { return }
        (textView as? EditorTextView)?.setInlayHints(values)
        displaysInlayHints = !values.isEmpty
    }

    package func showHover(_ text: String, atUTF16Offset offset: Int) {
        guard !text.isEmpty, let view = textView as? EditorTextView, view.window != nil,
              let anchor = view.anchorRect(atUTF16Offset: offset), anchor.intersects(view.visibleRect) else { return }

        let width: CGFloat = 440
        let font = NSFont.systemFont(ofSize: 12)
        let measured = (text as NSString).boundingRect(
            with: NSSize(width: width - 24, height: 6_000), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let height = min(280, max(42, ceil(measured.height) + 22))
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = measured.height + 22 > height
        scroll.autohidesScrollers = true
        if let body = scroll.documentView as? NSTextView {
            body.isEditable = false
            body.isSelectable = true
            body.font = font
            body.textColor = .labelColor
            body.drawsBackground = false
            body.textContainerInset = NSSize(width: 10, height: 9)
            body.string = text
        }
        let content = NSViewController()
        content.view = scroll
        let popover = NSPopover()
        popover.contentSize = NSSize(width: width, height: height)
        popover.contentViewController = content
        popover.behavior = .transient
        hoverPopover?.close()
        hoverPopover = popover
        popover.show(relativeTo: anchor, of: view, preferredEdge: .maxY)
    }

    @discardableResult
    package func showDiagnosticDetails(atUTF16Offset offset: Int) -> Bool {
        guard let id = boundDocumentID, let values = diagnostics[id]?.values else { return false }
        let matches = values.filter { diagnostic in
            diagnostic.range.location == offset || NSLocationInRange(offset, diagnostic.range)
        }
        guard !matches.isEmpty else { return false }
        showHover(diagnosticDetails(matches), atUTF16Offset: offset)
        return true
    }

    private func showDiagnostics(on line: Int) {
        guard let id = boundDocumentID, let values = diagnostics[id]?.values else { return }
        let map = coordinates()
        let matches = values.filter { map.uiPosition(atUTF16Offset: $0.range.location).line == line }
        guard let first = matches.first else { return }
        showHover(diagnosticDetails(matches), atUTF16Offset: first.range.location)
    }

    private func diagnosticDetails(_ diagnostics: [EditorDiagnostic]) -> String {
        diagnostics.sorted { $0.severity.rawValue < $1.severity.rawValue }.map { diagnostic in
            if let source = diagnostic.source, !source.isEmpty { return "\(diagnostic.message) (\(source))" }
            return diagnostic.message
        }.joined(separator: "\n\n")
    }

    @discardableResult
    package func applyTextEdits(_ edits: [EditorTextEdit], to id: DocumentID, revision: Int, actionName: String) -> Bool {
        guard let document = boundDocument, document.id == id, document.revision == revision,
              let storage = textView.textStorage, let edits = EditorTextEdit.ordered(edits, in: storage.string as NSString)
        else { return false }
        guard !edits.isEmpty else { return true }

        let selection = selectedUTF16Range
        let newStart = EditorTextEdit.translate(selection.location, pastInsertions: true, through: edits)
        let newEnd = EditorTextEdit.translate(NSMaxRange(selection), pastInsertions: selection.length == 0, through: edits)
        exitMultiEdit()
        let undo = textView.undoManager
        textView.breakUndoCoalescing()
        undo?.beginUndoGrouping()
        defer {
            undo?.endUndoGrouping()
            textView.breakUndoCoalescing()
        }
        suppressAutoIndent = true
        defer { suppressAutoIndent = false }
        guard textView.shouldChangeText(inRanges: edits.map { NSValue(range: $0.range) },
                                        replacementStrings: edits.map(\.newText)) else { return false }
        storage.beginEditing()
        for edit in edits.reversed() {
            storage.replaceCharacters(in: edit.range, with: edit.newText)
        }
        storage.endEditing()
        textView.didChangeText()
        undo?.setActionName(actionName)

        let updated = storage.string as NSString
        let start = TextCoordinateMap.clampToCharacterBoundary(newStart, in: updated)
        let end = TextCoordinateMap.clampToCharacterBoundary(newEnd, in: updated)
        textView.setSelectedRange(NSRange(location: start, length: max(0, end - start)))
        return true
    }

    // MARK: - NSTextViewDelegate

    package func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange,
                  replacementString text: String?) -> Bool {
        guard !suppressAutoIndent, let text = text, text == "\n" else { return true }

        let ns = textView.string as NSString
        let lineRange = ns.lineRange(for: NSRange(location: min(range.location, ns.length), length: 0))
        let line = ns.substring(with: lineRange)

        var indent = ""
        for ch in line {
            if ch == " " || ch == "\t" { indent.append(ch) }
            else { break }
        }
        guard !indent.isEmpty else { return true }

        suppressAutoIndent = true
        textView.insertText("\n" + indent, replacementRange: range)
        suppressAutoIndent = false
        return false
    }

    package func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                             range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), let id = boundDocumentID else { return }
        let start = surface.lfPosition(for: id, at: editedRange.location)
        let oldEnd = surface.lfPosition(for: id, at: NSMaxRange(editedRange) - delta)
        surface.updateCoordinates(for: id, text: textStorage.string, editedRange: editedRange, delta: delta)
        let newEnd = surface.lfPosition(for: id, at: NSMaxRange(editedRange))
        let points: SyntaxEdit.Points?
        if let start, let oldEnd, let newEnd {
            points = SyntaxEdit.Points(start: start, oldEnd: oldEnd, newEnd: newEnd)
        } else {
            points = nil
        }
        let oldLength = editedRange.length - delta
        storageEdit = !hasStorageEdit && oldLength >= 0
            ? SyntaxEdit(oldRange: NSRange(location: editedRange.location, length: oldLength),
                         newRange: editedRange, points: points)
            : nil
        hasStorageEdit = true
    }

    package func textDidChange(_ n: Notification) {
        guard !suppressTextChange else { return }
        publishTextChange()
    }

    func publishTextChange() {
        guard let id = boundDocumentID else { return }
        let edit = storageEdit
        storageEdit = nil
        hasStorageEdit = false
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        let previousRevision = boundRevision
        pendingEditRevision = boundRevision + 1
        documents.updateContent(id: id, content: textView.string)
        pendingEditRevision = nil
        if let document = boundDocument, document.id == id, document.revision != previousRevision {
            let semanticDamage = updateSyntax(for: document, edit: edit)
            if let edit, document.language != .markdown, let storage = textView.textStorage {
                let damage = [edit.newRange] + (semanticDamage.map { [$0] } ?? [])
                for range in visibleDamage(damage, in: storage) {
                    renderSyntax(for: document, in: storage, range: range)
                }
            } else {
                rehighlightAll()
            }
        }
        lineNumbers?.needsDisplay = true
        emitCursor()
    }

    package func textViewDidChangeSelection(_ n: Notification) {
        lineNumbers?.needsDisplay = true
        (textView as? EditorTextView)?.invalidateCurrentLine()
        emitCursor()
    }

    private func coordinates() -> TextCoordinateMap {
        guard let id = boundDocumentID else { return TextCoordinateMap("") }
        return surface.coordinates(for: id, text: textView.string)
    }

    private func emitCursor() {
        guard !suppressTextChange, delegate != nil else { return }
        let position = coordinates().uiPosition(atUTF16Offset: textView.selectedRange().location)
        delegate?.editorCursorMoved(self, line: position.line, col: position.column)
    }

    // MARK: - Find / Replace

    package func findNext(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Bool {
        guard !text.isEmpty else { return false }
        let ns = textView.string as NSString
        let start = NSMaxRange(textView.selectedRange())
        var opts: NSString.CompareOptions = []
        if !caseSensitive { opts.insert(.caseInsensitive) }
        if regex { opts.insert(.regularExpression) }
        var r = ns.range(of: text, options: opts, range: NSRange(location: start, length: ns.length - start))
        if r.location == NSNotFound {
            r = ns.range(of: text, options: opts, range: NSRange(location: 0, length: ns.length))
        }
        if r.location != NSNotFound {
            restoreWorkItem?.cancel()
            restoreWorkItem = nil
            textView.setSelectedRange(r)
            textView.scrollRangeToVisible(r)
            textView.showFindIndicator(for: r)
            return true
        }
        return false
    }

    package func findPrev(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Bool {
        guard !text.isEmpty else { return false }
        let source = textView.string
        let ns = source as NSString
        let end = textView.selectedRange().location
        let range: NSRange
        if regex {
            guard let expression = try? NSRegularExpression(pattern: text, options: caseSensitive ? [] : .caseInsensitive) else {
                return false
            }
            var previous: NSRange?
            var last: NSRange?
            expression.enumerateMatches(in: source, range: NSRange(location: 0, length: ns.length)) { match, _, stop in
                guard let match else { return }
                let range = match.range
                if NSMaxRange(range) <= end, range.location < end {
                    previous = range
                } else if previous != nil {
                    stop.pointee = true
                }
                last = range
            }
            guard let match = previous ?? last else { return false }
            range = match
        } else {
            let options: NSString.CompareOptions = caseSensitive ? [.backwards] : [.backwards, .caseInsensitive]
            let previous = ns.range(of: text, options: options, range: NSRange(location: 0, length: end))
            range = previous.location == NSNotFound ? ns.range(of: text, options: options) : previous
            guard range.location != NSNotFound else { return false }
        }
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
        return true
    }

    package func replaceCurrent(_ search: String, with repl: String, caseSensitive: Bool = false) -> Bool {
        let sel = textView.selectedRange()
        let selected = (textView.string as NSString).substring(with: sel)
        let match = caseSensitive ? selected == search : selected.caseInsensitiveCompare(search) == .orderedSame
        if match { textView.insertText(repl, replacementRange: sel) }
        return findNext(search, caseSensitive: caseSensitive)
    }

    package func replaceAll(_ search: String, with repl: String, caseSensitive: Bool = false) -> Int {
        guard !search.isEmpty else { return 0 }
        let ranges = allRanges(search, caseSensitive: caseSensitive)
        guard !ranges.isEmpty else { return 0 }
        var result = textView.string
        for r in ranges.reversed() {
            guard let sr = Range(r, in: result) else { continue }
            result.replaceSubrange(sr, with: repl)
        }
        textView.string = result
        publishTextChange()
        return ranges.count
    }

    package func matchCount(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Int {
        guard regex else { return allRanges(text, caseSensitive: caseSensitive).count }
        guard !text.isEmpty,
              let expression = try? NSRegularExpression(pattern: text, options: caseSensitive ? [] : .caseInsensitive)
        else { return 0 }
        let source = textView.string
        return expression.numberOfMatches(in: source, range: NSRange(location: 0, length: source.utf16.count))
    }

    private func allRanges(_ text: String, caseSensitive: Bool) -> [NSRange] {
        guard !text.isEmpty else { return [] }
        let ns = textView.string as NSString
        var opts: NSString.CompareOptions = []
        if !caseSensitive { opts.insert(.caseInsensitive) }
        var results: [NSRange] = []
        var pos = 0
        while pos < ns.length {
            let r = ns.range(of: text, options: opts, range: NSRange(location: pos, length: ns.length - pos))
            if r.location == NSNotFound { break }
            results.append(r)
            pos = NSMaxRange(r)
        }
        return results
    }

    package func goToLine(_ line: Int) {
        guard let range = coordinates().lineRange(forOneBasedLine: line) else { return }
        selectUTF16Range(NSRange(location: range.location, length: 0))
    }

    @discardableResult
    package func selectMatch(atLine line: Int, range: NSRange, preview: String) -> Bool {
        guard let lineRange = coordinates().lineRange(forOneBasedLine: line) else { return false }
        let text = textView.string as NSString
        let previewLength = (preview as NSString).length
        guard range.location >= 0, range.location <= previewLength,
              range.length >= 0, range.length <= previewLength - range.location,
              previewLength <= lineRange.length else { return false }
        var contentEnd = lineRange.location
        if lineRange.length > 0 {
            text.getLineStart(nil, end: nil, contentsEnd: &contentEnd,
                              for: NSRange(location: lineRange.location, length: 0))
        }
        let content = NSRange(location: lineRange.location, length: contentEnd - lineRange.location)
        guard text.substring(with: content).utf16.elementsEqual(preview.utf16) else { return false }
        return selectUTF16Range(NSRange(location: lineRange.location + range.location, length: range.length))
    }
}
