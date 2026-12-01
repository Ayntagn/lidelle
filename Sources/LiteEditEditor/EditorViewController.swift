import AppKit
import LiteEditCore
import LiteEditSyntax

package protocol EditorViewControllerDelegate: AnyObject {
    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int)
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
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

    @MainActor var paragraph: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = Theme.editorSpaceAdvance * CGFloat(tabWidth)
        paragraph.minimumLineHeight = Theme.editorLineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return paragraph
    }
}

package final class EditorViewController: NSViewController, NSTextViewDelegate {
    package static let viewportOcclusionDidChangeNotification =
        Notification.Name("LiteEdit.EditorViewportOcclusionDidChange")

    package weak var delegate: EditorViewControllerDelegate?
    package var onDefinitionClick: ((Int) -> Bool)?
    package var onPeekDefinitionClick: ((Int) -> Bool)?
    package var onTypeLanguageCharacter: ((String) -> Void)?
    package var onCancelLanguageHelp: (() -> Bool)?
    package var onResolveSymbolHover: ((EditorHoverRequest) async -> EditorHoverPresentation?)? {
        didSet { if isViewLoaded { configureHoverTracking() } }
    }
    package var onResignEditorFocus: (() -> Void)?
    package var onFocus: (() -> Void)?
    package var onExplicitDocumentEdit: ((Document, Int, [EditorTextEdit]) -> Void)?
    package var onSyntaxDocumentChanged: (() -> Void)?
    package weak var findHUD: NSView? {
        didSet {
            guard findHUD !== oldValue else { return }
            if let scrollView, scrollView.contentInsets.top != 0 {
                scrollView.contentInsets = NSEdgeInsetsZero
            }
            notifyViewportOcclusionChanged()
        }
    }
    package var viewportClipView: NSClipView? { scrollView?.contentView }

    package func notifyViewportOcclusionChanged() {
        clearObsoleteFindInset()
        NotificationCenter.default.post(name: Self.viewportOcclusionDidChangeNotification, object: self)
    }

    private(set) var scrollView: NSScrollView!
    private(set) var textView: NSTextView!
    var lineNumbers: LineNumberView?
    private let documents: DocumentStore
    private let paneID: PaneID?
    private let usesExplicitBinding: Bool
    private var isReadOnly = false
    private var snapshotPresentation = false
    private let presentations: EditorPresentationRegistry
    package let themeManager: ThemeManager?
    var themePalette: ThemePalette?
    private var editorBackgroundIsOpaque: Bool?
    private(set) var documentPresentation: DocumentPresentation?
    private let emptyStorage = NSTextStorage()
    private var viewports: [DocumentID: EditorViewportState] = [:]
    private var documentTextSettings: [DocumentID: EditorTextSettings] = [:]
    package private(set) var textSettings = EditorTextSettings()
    package var presentedDocumentID: DocumentID? { boundDocument?.id }
    package var selectedLanguage: DocumentLanguage? { boundDocument?.language }
    private let events: EventBus
    private var subscription: EventBus.Token?
    private var restoreWorkItem: DispatchWorkItem?
    var multiEditCursors: [NSRange] = []
    var primaryMultiSelection: NSRange?
    var nativeEditingSelections: [NSRange] = []
    var isInstallingEditingSelections = false
    var occurrenceSelections: [NSRange] = []
    var occurrenceUsesWordBoundaries = false
    var columnCaretX: CGFloat?
    var selectionHistory: [NSRange] = []
    var expandedSelection: NSRange?
    var occurrenceHighlights: [NSRange] = []
    var occurrenceWork: DispatchWorkItem?
    private var savedFolds: [DocumentID: PaneFoldState] = [:]
    private(set) var paneFolds = PaneFoldState()
    private(set) var effectiveLineEnding: String?

    let settings: ModuleSettingsStore?
    let acceptPredictionActionName: String
    var inlinePredictionCompletionVisible = false
    var inlinePredictionSignatureHelpVisible = false
    var inlinePredictionTabs: InlinePredictionTabLookup?
    var openPredictionDocuments: [Document] { documents.documents }
    var enabledViewportAids = Set(ViewportAid.allCases)
    package var onScopeJump: ((Int) -> Void)?
    package var onLineChangeClick: ((Int) -> Void)?
    package var lineChangeMenu: ((Int) -> NSMenu?)?
    var stickyOverlay: StickyScrollOverlayView?
    var stickyHeight: NSLayoutConstraint?
    var overviewBar: EditorOverviewBarView?
    var overviewWork: DispatchWorkItem?
    var scrollTrailing: NSLayoutConstraint?
    var bracketViewport: NSRange?
    var bracketTokens: [BracketTokenSpan] = []
    var bracketCaret: Int?
    var bracketPair: BracketPairMatch?
    var stickyOffset: Int?
    var stickyViewportHeight: CGFloat = 0
    var overviewFind: OverviewFind?
    var lineChangeRevision: Int?


    private static let fullHighlightThreshold = 100_000
    private static let sparseLayoutThreshold = 64 * 1024
    private var scrollHighlightItem: DispatchWorkItem?

    private var suppressTextChange = false
    private var suppressAutoIndent = false
    private var displayedDiagnostics: [EditorDiagnostic] = []
    private var displaysInlayHints = false
    var symbolHover: SymbolHoverInteraction?

    package init(
        documents: DocumentStore, events: EventBus, paneID: PaneID? = nil,
        presentations: EditorPresentationRegistry? = nil, themeManager: ThemeManager? = nil,
        settings: ModuleSettingsStore? = nil, usesExplicitBinding: Bool = false,
        acceptPredictionActionName: String = "Accept Prediction"
    ) {
        self.documents = documents
        self.events = events
        self.paneID = paneID
        self.usesExplicitBinding = usesExplicitBinding
        self.presentations = presentations ?? EditorPresentationRegistry(documents: documents, events: events,
                                                                         themeManager: themeManager)
        self.themeManager = themeManager
        self.settings = settings
        self.acceptPredictionActionName = acceptPredictionActionName
        super.init(nibName: nil, bundle: nil)
        self.presentations.register(self)
        subscription = events.subscribe { [weak self] event in self?.handle(event) }
        if let themeManager {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshTheme),
                                                   name: ThemeManager.didChangeNotification, object: themeManager)
        }
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let subscription {
            Task { @MainActor [events] in events.unsubscribe(subscription) }
        }
        if let documentPresentation, let textView {
            Task { @MainActor in
                if let layout = textView.layoutManager, layout.textStorage === documentPresentation.storage {
                    documentPresentation.storage.removeLayoutManager(layout)
                }
            }
        }
    }

    package func focus() {
        _ = view
        textView.window?.makeFirstResponder(textView)
    }

    package var isDocumentEditable: Bool { textView?.isEditable == true }
    package var displayedText: String { textView?.string ?? "" }

    package func refreshCursor() { emitCursor() }

    // MARK: - View lifecycle

    package override func loadView() {
        let wrapper = FlippedView()
        wrapper.clipsToBounds = true

        scrollView = EditorTextView.scrollableTextView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.clipsToBounds = true
        scrollView.contentView.clipsToBounds = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        textView = scrollView.documentView as? NSTextView
        // Select TextKit 1 so the editor can share storage and query its layout.
        _ = textView.layoutManager

        textView.isEditable = false
        textView.isSelectable = true
        textView.allowsUndo = false
        textView.isRichText = false
        textView.usesFindBar = false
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
        let input = textView as? EditorTextView
        input?.onFocus = { [weak self] in self?.onFocus?() }
        input?.onResignFocus = { [weak self] in
            guard let self else { return }
            self.finishMarkedText()
            self.symbolHover?.editorResignedFocus()
            self.dismissInlinePrediction()
            self.onResignEditorFocus?()
            self.documentPresentation?.breakUndoCoalescing(for: self)
        }
        input?.onMultiInsert = { [weak self] text in
            guard let self, self.acceptsEditorCommands, !self.multiEditCursors.isEmpty else { return false }
            self.multiEditInsert(text)
            return true
        }
        input?.onBeginComposition = { [weak self] in self?.exitMultiEdit() }
        input?.onTypeCharacter = { [weak self] character in
            guard let self else { return }
            self.updateInlinePrediction(afterTyping: character)
            self.onTypeLanguageCharacter?(character)
        }
        input?.onAcceptInlinePrediction = { [weak self] step in self?.acceptInlinePrediction(step: step) == true }
        input?.onDismissInlinePrediction = { [weak self] in self?.handleInlinePredictionEscape() == true }
        input?.onCancelLanguageHelp = { [weak self] in self?.onCancelLanguageHelp?() == true }
        input?.onDismissHover = { [weak self] in self?.dismissHoverOnEscape() == true }
        configureHoverTracking()
        input?.onSelectColumn = { [weak self] anchor, point in self?.selectColumn(from: anchor, to: point) }
        input?.foldState = paneFolds
        input?.onUnfold = { [weak self] line in self?.toggleFold(at: line, unfoldingOnly: true) }
        textView.layoutManager?.delegate = paneFolds
        input?.documentUndoManager = { [weak self] in self?.isDocumentEditable == true ? self?.documentPresentation?.undo : nil }
        input?.onBreakUndoCoalescing = { [weak self] in
            guard let self else { return }
            self.documentPresentation?.breakUndoCoalescing(for: self)
        }
        input?.onCompositionChange = { [weak self] in
            guard let self else { return }
            if (self.textView as? EditorTextView)?.isComposing == true {
                self.dismissInlinePrediction()
                self.documentPresentation?.prepareEdit(origin: self)
            } else {
                self.publishTextChange()
            }
        }
        input?.peekDefinitionClick = { [weak self] offset in self?.onPeekDefinitionClick?(offset) == true }
        (textView as? EditorTextView)?.definitionClick = { [weak self] offset in
            self?.onDefinitionClick?(offset) == true
        }
        (textView as? EditorTextView)?.onInsertIndent = { [weak self] in
            guard let self, self.textView.isEditable else { return false }
            let indent = self.indentUnit
            guard indent != "\t" else { return false }
            self.textView.insertText(indent, replacementRange: self.textView.selectedRange())
            return true
        }
        configureTextView()

        lineNumbers = LineNumberView(textView: textView) { [weak self] offset in
            self?.coordinates().uiLine(atUTF16Offset: offset) ?? 1
        }
        lineNumbers?.foldState = paneFolds
        lineNumbers?.onFoldClick = { [weak self] line in self?.toggleFold(at: line) }
        lineNumbers?.onLineChangeClick = { [weak self] line in self?.onLineChangeClick?(line) }
        lineNumbers?.lineChangeMenu = { [weak self] line in self?.lineChangeMenu?(line) }
        scrollTrailing = scrollView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor)
        lineNumbers?.onDiagnosticClick = { [weak self] line in self?.showDiagnostics(on: line) }

        wrapper.addSubview(scrollView)
        wrapper.addSubview(lineNumbers!)
        NSLayoutConstraint.activate([
            lineNumbers!.topAnchor.constraint(equalTo: wrapper.topAnchor),
            lineNumbers!.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            lineNumbers!.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: wrapper.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: lineNumbers!.trailingAnchor),
            scrollTrailing!,
            scrollView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )

        view = wrapper
        applyTheme(to: wrapper)
        wrapper.onAppearanceChange = { [weak self] in self?.refreshTheme() }
        presentActiveDocument()
    }

    @objc private func refreshTheme() {
        guard isViewLoaded else { return }
        applyTheme(to: view)
    }

    private func applyTheme(to view: NSView) {
        let palette = themeManager?.palette(for: view.effectiveAppearance)
        let drawsBackground = themeManager?.usesTranslucentEditor != true
        let paletteChanged = themePalette !== palette
        guard paletteChanged || editorBackgroundIsOpaque != drawsBackground else { return }
        editorBackgroundIsOpaque = drawsBackground
        let background = palette?.background ?? Theme.background
        if drawsBackground {
            scrollView.backgroundColor = background
            textView.backgroundColor = background
        }
        scrollView.drawsBackground = drawsBackground
        textView.drawsBackground = drawsBackground
        textView.insertionPointColor = palette?.cursor ?? Theme.cursor
        textView.selectedTextAttributes = [
            .backgroundColor: palette?.selection ?? Theme.selection,
            .foregroundColor: palette?.foreground ?? Theme.foreground,
        ]
        let input = textView as? EditorTextView
        input?.themePalette = palette
        lineNumbers?.applyTheme(palette, drawsBackground: drawsBackground)
        stickyOverlay?.palette = palette
        overviewBar?.palette = palette
        textView.setNeedsDisplay(textView.visibleRect)

        guard paletteChanged else { return }
        themePalette = palette
        synchronizeTypingAttributes()
        documentPresentation?.applyPalette(palette)
        displayDiagnostics(displayedDiagnostics)
    }

    package override func viewDidAppear() {
        super.viewDidAppear()
        guard paneID == nil, !usesExplicitBinding else { return }
        DispatchQueue.main.async { [weak self] in
            self?.focus()
        }
    }

    @objc private func boundsChanged(_ n: Notification) {
        let bounds = scrollView.contentView.bounds
        guard lastViewportBounds != bounds else { return }
        lastViewportBounds = bounds
        dismissHover()
        lineNumbers?.needsDisplay = true
        updateOverviewScroll()
        scheduleScrollHighlight()
        scheduleOccurrenceHighlight()
    }

    private var lastViewportBounds: NSRect?

    func scheduleScrollHighlight() {
        scrollHighlightItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.highlightVisible()
        }
        scrollHighlightItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: item)
    }

    package func setTextSettings(_ settings: EditorTextSettings) {
        guard let presentation = documentPresentation else { return }
        documentTextSettings[presentation.document.id] = settings
        refreshEditorConfig()
        lineNumbers?.needsDisplay = true
        (textView as? EditorTextView)?.invalidateCurrentLine()
    }

    package func refreshEditorConfig() {
        guard let document = boundDocument else { return }
        let updated = effectiveSettings(for: document)
        guard updated != textSettings else { return }
        let preservesViewport = textSettings.wrapsLines != updated.wrapsLines &&
            textView.layoutManager?.allowsNonContiguousLayout == true && restoreWorkItem == nil
        var viewport = preservesViewport ? EditorViewportState(textView: textView, scrollView: scrollView) : nil
        let caret = selectedUTF16Range
        let keepsCaretVisible = preservesViewport && (visibleCharacters().map {
            caret.location >= $0.location && caret.location <= NSMaxRange($0)
        } ?? false)
        textSettings = updated
        if !usesExplicitBinding || snapshotPresentation { documentPresentation?.setTabWidth(from: updated) }
        configureTextView()
        configureWhitespace()
        refreshFolds()
        if updated.wrapsLines { viewport?.scrollOrigin.x = 0 }
        viewport?.restore(textView: textView, scrollView: scrollView, prepareAnchor: layoutAroundViewportAnchor)
        if keepsCaretVisible { revealRange(caret) }
    }

    private func effectiveSettings(for document: Document) -> EditorTextSettings {
        let baseline = documentTextSettings[document.id] ?? EditorTextSettings()
        let config = document.editorConfig
        effectiveLineEnding = config?.endOfLine?.text
        let tabWidth = config?.tabWidth ?? baseline.tabWidth
        let indentWidth = config?.indentSize ?? (config?.indentSizeUsesTabWidth == true ? tabWidth : baseline.indentWidth)
        return EditorTextSettings(wrapsLines: baseline.wrapsLines,
                                  usesTabs: config?.indentStyle.map { $0 == .tab } ?? baseline.usesTabs,
                                  tabWidth: tabWidth, indentWidth: indentWidth)
    }

    package var indentUnit: String {
        let width = textSettings.indentWidth
        let tabs = textSettings.usesTabs ? width / textSettings.tabWidth : 0
        return String(repeating: "\t", count: tabs) + String(repeating: " ", count: width - tabs * textSettings.tabWidth)
    }

    func synchronizeParagraph() {
        if let tabWidth = documentPresentation?.tabWidth { textSettings.tabWidth = tabWidth }
        let paragraph = documentPresentation?.paragraph ?? textSettings.paragraph
        textView.defaultParagraphStyle = paragraph
        synchronizeTypingAttributes()
    }

    private func synchronizeTypingAttributes() {
        textView.typingAttributes = [
            .font: Theme.editorFont, .foregroundColor: themePalette?.foreground ?? Theme.foreground,
            .paragraphStyle: textView.defaultParagraphStyle ?? textSettings.paragraph,
        ]
    }

    func viewportBeforeFontChange() -> EditorViewportState? {
        guard isViewLoaded, !view.isHiddenOrHasHiddenAncestor, restoreWorkItem == nil else { return nil }
        return viewportForMutation()
    }

    func applyFontSize(restoring viewport: EditorViewportState?) {
        guard isViewLoaded else { return }
        synchronizeParagraph()
        lineNumbers?.applyFontSize()
        view.layoutSubtreeIfNeeded()
        viewport?.restore(textView: textView, scrollView: scrollView, restoreSelection: false,
                          prepareAnchor: layoutAroundViewportAnchor)
        fontSizeDidChangeForViewportAids()
        textView.setNeedsDisplay(textView.visibleRect)
    }

    private func configureTextView() {
        synchronizeParagraph()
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
        case .activeDocumentChanged where paneID == nil, .paneLayoutChanged where paneID != nil:
            if isViewLoaded, !usesExplicitBinding { presentActiveDocument() }
        case .moduleSettingsChanged(.viewportAid), .moduleSettingsChanged(.invisibleCharacters):
            if isViewLoaded { configureViewportAids() }
        case .moduleSettingsChanged(.inlineBlame):
            if settings?.inlineBlameEnabled != true { clearInlineBlame() }
        case .moduleSettingsChanged(.inlinePrediction):
            if settings?.inlinePredictionEnabled == false {
                dismissInlinePrediction()
                inlinePredictionTabs = nil
            }
        case let .documentLanguageChanged(id) where presentedDocumentID == id:
            dismissInlinePrediction()
        case let .documentEditabilityChanged(id), let .documentContentChanged(id, _):
            if isViewLoaded, documentPresentation?.document.id == id,
               let document = documents.document(id: id) {
                textView.isEditable = !isReadOnly && !document.isStreaming && !document.isAssetPlaceholder
                if !textView.isEditable { dismissInlinePrediction() }
            }
        case let .documentClosed(id):
            savedFolds[id] = nil
            viewports[id] = nil
            documentTextSettings[id] = nil
        default:
            break
        }
    }

    package func makeBoundEditor() -> EditorViewController {
        EditorViewController(documents: documents, events: events, presentations: presentations,
                             themeManager: themeManager, settings: settings, usesExplicitBinding: true,
                             acceptPredictionActionName: acceptPredictionActionName)
    }

    package func bindReviewDocument(_ document: Document?, snapshot: Bool = false, firstLine: Int = 1) {
        precondition(usesExplicitBinding)
        _ = view
        setReviewReadOnly(true)
        present(document, snapshot: snapshot, firstLine: firstLine)
    }

    /// Final disposal after the floating editor is unmounted. Detaching a
    /// document normally keeps an empty TextKit stack ready for the next bind.
    package func disposeBoundEditor() {
        precondition(usesExplicitBinding)
        if let subscription {
            events.unsubscribe(subscription)
            self.subscription = nil
        }
        NotificationCenter.default.removeObserver(self)
        guard isViewLoaded else { return }
        (view as? FlippedView)?.onAppearanceChange = nil
        detachDocument()
        let layout = textView.layoutManager
        textView.delegate = nil
        scrollView.documentView = nil
        if let layout, layout.textStorage === emptyStorage { emptyStorage.removeLayoutManager(layout) }
    }

    package func setReviewReadOnly(_ readOnly: Bool) {
        precondition(usesExplicitBinding)
        if readOnly {
            finishMarkedText()
            dismissInlinePrediction()
        }
        isReadOnly = readOnly || snapshotPresentation
        if let document = boundDocument {
            textView.isEditable = !isReadOnly && !document.isStreaming && !document.isAssetPlaceholder
        }
    }

    package var reviewDocument: Document? { boundDocument }
    package var hasExplicitDocumentBinding: Bool { usesExplicitBinding }
    package var reviewFirstLine: Int { (lineNumbers?.lineNumberOffset ?? 0) + 1 }

    private func presentActiveDocument() {
        guard !usesExplicitBinding else { return }
        let id = paneID.map { documents.paneTree.activeDocumentID(in: $0) } ?? documents.activeDocumentID
        let document = id.flatMap(documents.document(id:))
        present(document)
    }

    private func present(_ document: Document?, snapshot: Bool = false, firstLine: Int = 1) {
        guard document?.id != documentPresentation?.document.id else { return }

        captureViewport()
        unbindDocument()
        guard let document else {
            presentations.trimInactivePresentations()
            return
        }

        suppressTextChange = true
        textSettings = effectiveSettings(for: document)
        let folds = savedFolds[document.id] ?? PaneFoldState()
        savedFolds[document.id] = folds
        selectFoldState(folds)
        snapshotPresentation = snapshot
        lineNumbers?.lineNumberOffset = firstLine - 1
        let presentation = snapshot
            ? DocumentPresentation(document, textSettings: textSettings, registry: presentations, palette: themePalette)
            : presentations.presentation(for: document, textSettings: textSettings, palette: themePalette)
        documentPresentation = presentation
        presentations.trimInactivePresentations()
        attachLayout(to: presentation.storage)
        presentation.activateSyntax()
        if !usesExplicitBinding || snapshot { presentation.setTabWidth(from: textSettings) }
        textView.isEditable = !isReadOnly && !document.isStreaming && !document.isAssetPlaceholder
        configureTextView()
        presentation.applyPalette(themePalette)
        refreshLanguageDecorations()
        suppressTextChange = false
        lineNumbers?.needsDisplay = true
        configureViewportAids()
        scheduleViewportRestore()
    }

    package func detachDocument() {
        unbindDocument()
        presentations.trimInactivePresentations()
    }

    private func unbindDocument() {
        guard isViewLoaded, let presentation = documentPresentation else { return }
        // Finish marked text before detaching its NSTextView from the shared document.
        finishMarkedText()
        dismissHover()
        dismissInlinePrediction()
        inlinePredictionTabs = nil
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        scrollHighlightItem?.cancel()
        occurrenceWork?.cancel()
        clearOccurrenceHighlight()
        clearInlineBlame()
        selectionHistory.removeAll()
        expandedSelection = nil
        presentation.breakUndoCoalescing(for: self)
        suppressTextChange = true
        exitMultiEdit()
        displayDiagnostics([])
        displayInlayHints([])
        resetViewportAids()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        attachLayout(to: emptyStorage)
        selectFoldState(PaneFoldState())
        textView.isEditable = false
        documentPresentation = nil
        if snapshotPresentation {
            snapshotPresentation = false
            savedFolds[presentation.document.id] = nil
            viewports[presentation.document.id] = nil
            documentTextSettings[presentation.document.id] = nil
            presentation.close()
        }
        configureViewportAids()
        suppressTextChange = false
    }

    private func selectFoldState(_ state: PaneFoldState) {
        paneFolds = state
        textView.layoutManager?.delegate = state
        lineNumbers?.foldState = state
        (textView as? EditorTextView)?.foldState = state
    }

    private func attachLayout(to storage: NSTextStorage) {
        guard let layout = textView.layoutManager, layout.textStorage !== storage else { return }
        // replaceTextStorage would move every layout manager on the old
        // storage. Only this pane's manager should change buffers.
        layout.textStorage?.removeLayoutManager(layout)
        // Sparse layout is useful once the buffer is large enough that
        // measuring the intervening text noticeably costs time and memory.
        layout.allowsNonContiguousLayout = storage.length >= Self.sparseLayoutThreshold
        storage.addLayoutManager(layout)
    }

    package func captureViewport() {
        guard restoreWorkItem == nil, let id = boundDocument?.id else { return }
        viewports[id] = EditorViewportState(textView: textView, scrollView: scrollView)
    }

    package func viewportState(for id: DocumentID) -> EditorViewportState? {
        if boundDocument?.id == id { captureViewport() }
        return viewports[id]
    }

    package func setViewportState(_ state: EditorViewportState, for id: DocumentID, revealingSelection: Bool = false) {
        viewports[id] = state
        if id == boundDocument?.id { scheduleViewportRestore(revealingSelection: revealingSelection) }
    }

    package func caretOffset(for id: DocumentID) -> Int {
        viewportState(for: id)?.caretOffset ?? 0
    }

    package func setCaretOffset(_ offset: Int, for id: DocumentID) {
        var state = viewports[id] ?? EditorViewportState()
        state.caretOffset = offset
        setViewportState(state, for: id)
    }

    func viewportForMutation() -> EditorViewportState? {
        guard let id = boundDocument?.id else { return nil }
        if restoreWorkItem != nil, let saved = viewports[id] { return saved }
        return EditorViewportState(textView: textView, scrollView: scrollView)
    }

    func rebaseCachedViewport(for id: DocumentID, through edits: [EditorTextEdit], in text: NSString) {
        viewports[id]?.rebase(through: edits, in: text)
        if boundDocument?.id == id {
            paneFolds.rebase(through: edits, in: textView)
            selectionHistory.removeAll()
            expandedSelection = nil
            occurrenceSelections.removeAll()
        } else if !edits.isEmpty {
            savedFolds[id] = nil
        }
    }

    func restoreViewportAfterMutation(_ state: EditorViewportState) {
        enableSparseLayoutIfNeeded()
        if let id = boundDocument?.id { viewports[id] = state }
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        suppressTextChange = true
        exitMultiEdit()
        for range in state.selections { revealFold(for: range) }
        state.restore(textView: textView, scrollView: scrollView, prepareAnchor: layoutAroundViewportAnchor)
        if state.followsCaret { revealRange(selectedUTF16Range) }
        suppressTextChange = false
    }

    private func scheduleViewportRestore(revealingSelection: Bool = false) {
        restoreWorkItem?.cancel()
        guard let document = boundDocument else { return }
        let id = document.id
        let revision = document.revision
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreWorkItem = nil
            guard self.boundDocument?.id == id, self.boundDocument?.revision == revision else { return }
            self.restoreViewport(for: id, revealingSelection: revealingSelection)
        }
        restoreWorkItem = item
        DispatchQueue.main.async(execute: item)
    }

    package func restoreViewportBeforePresentation() {
        guard let id = boundDocument?.id, let item = restoreWorkItem else { return }
        item.cancel()
        restoreWorkItem = nil
        restoreViewport(for: id, revealingSelection: false)
    }

    private func restoreViewport(for id: DocumentID, revealingSelection: Bool) {
        let state = viewports[id] ?? EditorViewportState()
        for range in state.selections { revealFold(for: range) }
        state.restore(textView: textView, scrollView: scrollView, prepareAnchor: layoutAroundViewportAnchor)
        if state.followsCaret || revealingSelection { revealRange(selectedUTF16Range) }
        highlightVisible()
        emitCursor()
    }

    func finishDocumentEdit(editedRange: NSRange? = nil, lineCountChanged: Bool = false) {
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        enableSparseLayoutIfNeeded()
        dismissHover()
        if !isTypingInsertion { dismissInlinePrediction() }
        clearInlineBlame()
        refreshLanguageDecorations()
        if let document = boundDocument, lineChangeRevision != document.revision || document.isModified {
            clearLineChanges(refreshOverview: false)
        }
        syntaxViewportChanged()
        scheduleOccurrenceHighlight()
        scheduleOverviewRebuild()
        lineNumbers?.invalidateEdit(at: editedRange?.location, lineCountChanged: lineCountChanged)
        (textView as? EditorTextView)?.invalidateWhitespaceSelection()
        emitCursor()
    }

    private func enableSparseLayoutIfNeeded() {
        if let layout = textView.layoutManager, let length = textView.textStorage?.length,
           length >= Self.sparseLayoutThreshold, !layout.allowsNonContiguousLayout {
            layout.allowsNonContiguousLayout = true
        }
    }

    private func highlightVisible() {
        guard let presentation = documentPresentation else { return }
        let visible = visibleCharacters()
        updateSyntaxViewport(visible)
        updateOverviewScroll(visible)
        for range in currentHighlightTargets(visible: visible) {
            presentation.highlight(range)
        }
    }

    func visibleCharacters() -> NSRange? {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
        let origin = textView.textContainerOrigin
        let rect = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        guard glyphRange.length > 0 else { return nil }
        let visible = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        return visible.length > 0 ? visible : nil
    }

    private func bufferedViewport(length: Int, visible: NSRange) -> NSRange {
        let buffer = 3_000
        let start = max(0, visible.location - buffer)
        let end = min(length, NSMaxRange(visible) + buffer)
        return NSRange(location: start, length: end - start)
    }

    var boundDocument: Document? { documentPresentation?.document }

    func currentHighlightTargets(visible: NSRange? = nil) -> [NSRange] {
        guard let storage = documentPresentation?.storage, storage.length > 0 else { return [] }
        if storage.length <= Self.fullHighlightThreshold { return [NSRange(location: 0, length: storage.length)] }
        guard let visible = visible ?? visibleCharacters() else { return [] }
        let buffered = bufferedViewport(length: storage.length, visible: visible)
        let text = storage.string as NSString
        if !paneFolds.hasHiddenText { return [text.lineRange(for: buffered)] }
        return paneFolds.visibleParts(of: buffered).map { text.lineRange(for: $0) }
    }

    package func setSemanticTokens(
        _ tokens: [SemanticTokenSpan], for id: DocumentID, revision: Int, language: DocumentLanguage
    ) {
        presentations.setSemanticTokens(tokens, for: id, revision: revision, language: language)
    }

    package func setDecorationProvider(_ provider: (any EditorDecorationProvider)?, for layer: EditorDecorationLayer) {
        documentPresentation?.setDecorationProvider(provider, for: layer)
    }

    // MARK: - Language intelligence

    package var selectedUTF16Range: NSRange {
        textView?.selectedRange() ?? NSRange(location: 0, length: 0)
    }

    package var navigationOffset: Int {
        if restoreWorkItem != nil, let id = boundDocument?.id { return viewports[id]?.caretOffset ?? 0 }
        return selectedUTF16Range.location
    }

    package var navigationPosition: (line: Int, column: Int) {
        coordinates().uiPosition(atUTF16Offset: navigationOffset)
    }

    @discardableResult
    package func selectUTF16Range(_ range: NSRange) -> Bool {
        guard selectNavigationRange(range) else { return false }
        focus()
        return true
    }

    private func selectNavigationRange(_ range: NSRange, findIndicator: Bool = false) -> Bool {
        guard let textView, let length = textView.textStorage?.length, range.fitsUTF16(in: length) else {
            return false
        }
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        exitMultiEdit()
        revealFold(for: range)
        textView.setSelectedRange(range)
        revealRange(range)
        if findIndicator, range.length > 0 { textView.showFindIndicator(for: range) }
        return true
    }

    package func restoreNavigationOffset(_ offset: Int) {
        guard let storage = textView.textStorage else { return }
        let offset = TextCoordinateMap.clampToCharacterBoundary(offset, in: storage.string as NSString)
        selectUTF16Range(NSRange(location: offset, length: 0))
    }

    package func setDiagnostics(_ diagnostics: [EditorDiagnostic], for id: DocumentID, revision: Int) {
        presentations.setDiagnostics(diagnostics, for: id, revision: revision)
    }

    package func setBlameAnnotations(_ labels: [Int: String], visible: Bool, onSelect: ((Int) -> Void)? = nil) {
        lineNumbers?.blameLabels = labels
        lineNumbers?.showsBlame = visible
        lineNumbers?.onBlameClick = onSelect
        if let width = lineNumbers?.requestedWidth { stickyOverlay?.gutterWidth = width }
    }

    package func setInlayHints(_ hints: [EditorInlayHint], for id: DocumentID, revision: Int) {
        presentations.setInlayHints(hints, for: id, revision: revision)
    }

    func refreshLanguageDecorations() {
        let (diagnostics, inlayHints) = presentations.languageDecorations(for: boundDocument)
        displayDiagnostics(diagnostics)
        displayInlayHints(inlayHints)
    }

    private func displayDiagnostics(_ values: [EditorDiagnostic]) {
        guard !displayedDiagnostics.isEmpty || !values.isEmpty,
              let storage = textView.textStorage, let layout = textView.layoutManager else { return }
        DiagnosticDecorations.render(values, in: storage, layout: layout,
                                     replacingExisting: !displayedDiagnostics.isEmpty, palette: themePalette)
        displayedDiagnostics = values
        var severities: [Int: EditorDiagnostic.Severity] = [:]
        let coordinates = coordinates()
        for diagnostic in values {
            let line = coordinates.uiPosition(atUTF16Offset: diagnostic.range.location).line
            if diagnostic.severity.rawValue < (severities[line]?.rawValue ?? Int.max) {
                severities[line] = diagnostic.severity
            }
        }
        if lineNumbers?.diagnosticSeverities != severities {
            lineNumbers?.diagnosticSeverities = severities
            scheduleOverviewRebuild()
        }
    }

    private func displayInlayHints(_ values: [EditorInlayHint]) {
        guard displaysInlayHints || !values.isEmpty else { return }
        (textView as? EditorTextView)?.setInlayHints(values)
        displaysInlayHints = !values.isEmpty
    }

    func makeHoverRequest(at offset: Int, isPassive: Bool) -> EditorHoverRequest? {
        guard let document = boundDocument, let text = textView as? EditorTextView, !text.isComposing,
              !text.isHiddenOrHasHiddenAncestor else { return nil }
        let reference = LocalSymbolHoverResolver.reference(in: document.content as NSString, at: offset, allowEnd: !isPassive)
        let matches = displayedDiagnostics.filter { $0.range.location == offset || NSLocationInRange(offset, $0.range) }
        guard !isPassive || reference != nil || !matches.isEmpty else { return nil }
        return EditorHoverRequest(document: document, offset: offset, reference: reference,
                                  diagnostics: matches.map(\.message), isPassive: isPassive)
    }

    func diagnosticHoverRange(at offset: Int) -> NSRange? {
        displayedDiagnostics.first { $0.range.location == offset || NSLocationInRange(offset, $0.range) }?.range
    }

    private func configureHoverTracking() {
        guard let input = textView as? EditorTextView else { return }
        input.onHoverOffset = onResolveSymbolHover == nil ? nil : { [weak self] offset in self?.hoverPointerMoved(to: offset) }
        if onResolveSymbolHover == nil { dismissHover() }
    }

    package func caretScreenRect(at offset: Int) -> NSRect? {
        guard let textView = textView as? EditorTextView, let window = textView.window,
              !textView.isHiddenOrHasHiddenAncestor,
              let anchor = textView.anchorRect(atUTF16Offset: offset, requiringViewportLayout: true),
              isExposed(anchor, in: textView) else { return nil }
        return window.convertToScreen(textView.convert(anchor, to: nil))
    }

    package func localDocumentSymbols(for document: Document) async -> [SyntaxDocumentSymbol] {
        guard boundDocument?.id == document.id, let documentPresentation else { return [] }
        return await documentPresentation.syntax.documentSymbols(for: document)
    }

    package func localEnclosingSymbols(at offset: Int) -> [DocumentSymbol]? {
        guard let presentation = documentPresentation, !presentation.hasPendingText else { return nil }
        return presentation.syntax.readyEnclosingSymbols(for: presentation.document, at: offset)
    }

    package func localHoverDeclarations(for request: EditorHoverRequest) async -> [LocalSymbolHoverResolver.Declaration] {
        guard let reference = request.reference, boundDocument?.id == request.document.id,
              let documentPresentation else { return [] }
        return await documentPresentation.syntax.hoverDeclarations(for: request.document, reference: reference)
    }

    package func finishMarkedText() {
        if textView?.hasMarkedText() == true { textView.unmarkText() }
    }

    @discardableResult
    package func showDiagnosticDetails(atUTF16Offset offset: Int) -> Bool {
        let matches = displayedDiagnostics.filter { diagnostic in
            diagnostic.range.location == offset || NSLocationInRange(offset, diagnostic.range)
        }
        guard !matches.isEmpty else { return false }
        showHover(diagnosticDetails(matches), atUTF16Offset: offset)
        return true
    }

    private func showDiagnostics(on line: Int) {
        let map = coordinates()
        let matches = displayedDiagnostics.filter { map.uiPosition(atUTF16Offset: $0.range.location).line == line }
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
        guard !usesExplicitBinding || (!isReadOnly && boundDocument?.id == id) else { return false }
        return presentations.applyTextEdits(edits, to: id, revision: revision, actionName: actionName)
    }

    package func applyTextEditGroups(_ groups: [EditorTextEditGroup], actionName: String) -> Bool {
        guard !usesExplicitBinding || (!isReadOnly && groups.allSatisfy { $0.documentID == boundDocument?.id }) else { return false }
        return presentations.applyTextEditGroups(groups, actionName: actionName)
    }

    // MARK: - NSTextViewDelegate

    package func textView(_ textView: NSTextView, shouldChangeTextInRanges ranges: [NSValue],
                          replacementStrings strings: [String]?) -> Bool {
        if isReadOnly { return strings == nil }
        guard !suppressTextChange, let strings, ranges.count == strings.count,
              let documentPresentation else { return strings == nil }
        let edits = zip(ranges, strings).map { EditorTextEdit(range: $0.0.rangeValue, newText: $0.1) }
        if let edit = edits.first, edits.count == 1, autoIndent(in: edit, textView: textView) { return false }
        return documentPresentation.prepareEdit(origin: self, proposed: edits)
    }

    private func autoIndent(in edit: EditorTextEdit, textView: NSTextView) -> Bool {
        guard !suppressAutoIndent, edit.newText == "\n", (textView as? EditorTextView)?.isComposing != true else {
            return false
        }
        let range = edit.range
        let ns = textView.string as NSString
        let lineRange = ns.lineRange(for: NSRange(location: min(range.location, ns.length), length: 0))
        let line = ns.substring(with: lineRange)

        var indent = ""
        for ch in line {
            if ch == " " || ch == "\t" { indent.append(ch) }
            else { break }
        }
        let lineEnding = effectiveLineEnding ?? "\n"
        guard !indent.isEmpty || lineEnding != "\n" else { return false }

        suppressAutoIndent = true
        textView.insertText(lineEnding + indent, replacementRange: range)
        suppressAutoIndent = false
        return true
    }

    var isTypingInsertion: Bool { (textView as? EditorTextView)?.isTypingInsertion == true }

    package func textDidChange(_ n: Notification) { publishTextChange() }

    private func publishTextChange() {
        guard !suppressTextChange, (textView as? EditorTextView)?.isComposing != true else { return }
        documentPresentation?.finishNativeEdit(from: self)
    }

    package func textViewDidChangeSelection(_ n: Notification) {
        validateInlinePredictionSelection()
        lineNumbers?.invalidateSelectionChange()
        if let input = textView as? EditorTextView {
            if !input.isComposing { input.preserveTypingMetrics() }
            input.invalidateCurrentLine()
        }
        if let view = textView as? EditorTextView, let blame = view.inlineBlame,
           !NSLocationInRange(view.selectedRange().location, blame.range),
           view.selectedRange().location != blame.contentEnd {
            clearInlineBlame()
        }
        if !suppressTextChange {
            if !isInstallingEditingSelections, !multiEditCursors.isEmpty,
               textView.selectedRanges.map(\.rangeValue) != nativeEditingSelections {
                discardEditingSelections()
            }
            if let expandedSelection, expandedSelection != selectedUTF16Range {
                selectionHistory.removeAll()
                self.expandedSelection = nil
            }
            if let first = occurrenceSelections.first,
               multiEditCursors.isEmpty && first != selectedUTF16Range {
                occurrenceSelections.removeAll()
            }
            if paneFolds.touchesHidden(selectedUTF16Range) { revealFold(for: selectedUTF16Range) }
            updateBracketCaret()
            updateOverviewCursor()
            scheduleOccurrenceHighlight()
            (textView as? EditorTextView)?.invalidateWhitespaceSelection()
        }
        emitCursor()
    }

    func coordinates() -> TextCoordinateMap {
        documentPresentation?.coordinates() ?? TextCoordinateMap("")
    }

    private func emitCursor() {
        guard !suppressTextChange, isViewLoaded, delegate != nil else { return }
        let position = navigationPosition
        delegate?.editorCursorMoved(self, line: position.line, col: position.column)
    }

    // MARK: - Find / Replace

    package func findNext(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Bool {
        find(text, caseSensitive: caseSensitive, regex: regex, backwards: false)
    }

    package func findPrev(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Bool {
        find(text, caseSensitive: caseSensitive, regex: regex, backwards: true)
    }

    private func find(_ query: String, caseSensitive: Bool, regex: Bool, backwards: Bool) -> Bool {
        guard !query.isEmpty else { return false }
        let source = textView.string
        let selection = textView.selectedRange()
        if regex {
            guard let expression = regularExpression(query, caseSensitive: caseSensitive) else { return false }
            return findRegex(expression, in: source, selection: selection, backwards: backwards)
        }

        return findAdjacentMatch(to: selection, backwards: backwards) { visit in
            enumerateLiteralFindMatches(query, in: source as NSString, caseSensitive: caseSensitive, visit: visit)
        }
    }

    private func regularExpression(_ query: String, caseSensitive: Bool) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : .caseInsensitive)
    }

    private func findRegex(_ expression: NSRegularExpression, in source: String, selection: NSRange,
                           backwards: Bool) -> Bool {
        findAdjacentMatch(to: selection, backwards: backwards) { visit in
            expression.enumerateMatches(in: source, range: NSRange(location: 0, length: source.utf16.count)) { match, _, stop in
                if let match, !visit(match.range) { stop.pointee = true }
            }
        }
    }

    private func findAdjacentMatch(to selection: NSRange, backwards: Bool,
                                   enumerate: ((NSRange) -> Bool) -> Void) -> Bool {
        var wrapped: NSRange?
        var adjacent: NSRange?
        let start = NSMaxRange(selection)
        enumerate { range in
            if backwards {
                if NSMaxRange(range) <= selection.location, range.location < selection.location { adjacent = range }
                else if adjacent != nil { return false }
                wrapped = range
            } else {
                if wrapped == nil { wrapped = range }
                // A zero-width match already at the caret must advance or wrap.
                if range.location >= start, range.length > 0 || range.location != selection.location {
                    adjacent = range
                    return false
                }
            }
            return true
        }
        guard let range = adjacent ?? wrapped else { return false }
        return selectNavigationRange(range, findIndicator: true)
    }

    package func replaceCurrent(_ search: String, with repl: String, caseSensitive: Bool = false,
                                regex: Bool = false) -> Bool {
        guard textView.isEditable, !textView.hasMarkedText(), !search.isEmpty else { return false }
        let selection = textView.selectedRange()
        let source = textView.string
        var replaced = false
        if regex {
            guard let expression = regularExpression(search, caseSensitive: caseSensitive) else { return false }
            var selectedMatch: NSTextCheckingResult?
            expression.enumerateMatches(in: source, range: NSRange(location: 0, length: source.utf16.count)) { match, _, stop in
                guard let match else { return }
                if match.range == selection { selectedMatch = match }
                if match.range.location >= selection.location { stop.pointee = true }
            }
            if let selectedMatch, let document = boundDocument {
                let replacement = expression.replacementString(for: selectedMatch, in: source, offset: 0, template: repl)
                replaced = applyTextEdits([EditorTextEdit(range: selection, newText: replacement)],
                                          to: document.id, revision: document.revision, actionName: "Replace")
            }
            return findRegex(expression, in: textView.string, selection: textView.selectedRange(), backwards: false) || replaced
        }
        let selected = (source as NSString).substring(with: selection)
        let match = caseSensitive ? selected == search : selected.caseInsensitiveCompare(search) == .orderedSame
        if match { textView.insertText(repl, replacementRange: selection) }
        return findNext(search, caseSensitive: caseSensitive)
    }

    package func replaceAll(_ search: String, with repl: String, caseSensitive: Bool = false, regex: Bool = false) -> Int {
        guard textView.isEditable, !textView.hasMarkedText(), !search.isEmpty, let document = boundDocument else { return 0 }
        var edits: [EditorTextEdit] = []
        if regex {
            guard let expression = regularExpression(search, caseSensitive: caseSensitive) else { return 0 }
            let source = textView.string
            expression.enumerateMatches(in: source, range: NSRange(location: 0, length: source.utf16.count)) { match, _, _ in
                guard let match else { return }
                let replacement = expression.replacementString(for: match, in: source, offset: 0, template: repl)
                edits.append(EditorTextEdit(range: match.range, newText: replacement))
            }
        } else {
            edits = allRanges(search, caseSensitive: caseSensitive).map { EditorTextEdit(range: $0, newText: repl) }
        }
        guard !edits.isEmpty, applyTextEdits(edits, to: document.id, revision: document.revision, actionName: "Replace All")
        else { return 0 }
        return edits.count
    }

    package func matchCount(_ text: String, caseSensitive: Bool = false, regex: Bool = false) -> Int {
        guard regex else { return allRanges(text, caseSensitive: caseSensitive).count }
        guard !text.isEmpty, let expression = regularExpression(text, caseSensitive: caseSensitive) else { return 0 }
        let source = textView.string
        return expression.numberOfMatches(in: source, range: NSRange(location: 0, length: source.utf16.count))
    }

    private func allRanges(_ text: String, caseSensitive: Bool) -> [NSRange] {
        var results: [NSRange] = []
        enumerateLiteralFindMatches(text, in: textView.string as NSString, caseSensitive: caseSensitive) { range in
            results.append(range)
            return true
        }
        return results
    }

    func enumerateLiteralFindMatches(_ query: String, in text: NSString, caseSensitive: Bool,
                                     visit: (NSRange) -> Bool) {
        guard !query.isEmpty else { return }
        let options: NSString.CompareOptions = caseSensitive ? [] : .caseInsensitive
        var start = 0
        while start < text.length {
            let range = text.range(of: query, options: options, range: NSRange(location: start, length: text.length - start))
            guard range.location != NSNotFound, range.length > 0, visit(range) else { break }
            start = NSMaxRange(range)
        }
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
