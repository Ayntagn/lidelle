import AppKit
import LiteEditCore
import LiteEditSyntax

package protocol EditorViewControllerDelegate: AnyObject {
    func editorCursorMoved(_ vc: EditorViewController, line: Int, col: Int)
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

package final class EditorViewController: NSViewController, NSTextViewDelegate, NSTextStorageDelegate {
    package weak var delegate: EditorViewControllerDelegate?

    private(set) var scrollView: NSScrollView!
    private(set) var textView: NSTextView!
    private var lineNumbers: LineNumberView?
    private var renderer = DecorationRenderer(engine: RegexSyntaxEngine.cached(for: .plainText))
    private let surface = EditorSurface()
    private let documents: DocumentStore
    private var boundDocumentID: DocumentID?
    private var boundRevision = 0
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

        scrollView = NSTextView.scrollableTextView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.borderType = .noBorder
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

        let tabW = " ".size(withAttributes: [.font: Theme.editorFont]).width * 4
        let para = NSMutableParagraphStyle()
        para.tabStops = []
        para.defaultTabInterval = tabW
        textView.defaultParagraphStyle = para
        textView.typingAttributes = [
            .font: Theme.editorFont,
            .foregroundColor: Theme.foreground,
            .paragraphStyle: para,
        ]

        lineNumbers = LineNumberView(textView: textView) { [weak self] offset in
            self?.coordinates().uiPosition(atUTF16Offset: offset).line ?? 1
        }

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

    // MARK: - Document

    private func handle(_ event: EditorEvent) {
        switch event {
        case .activeDocumentChanged:
            if isViewLoaded { presentActiveDocument() }

        case let .documentClosed(id):
            surface.remove(id)

        case let .documentContentChanged(id, revision) where id == boundDocumentID:
            guard let document = documents.document(id: id), document.revision == revision else { return }
            if pendingEditRevision == revision {
                boundRevision = revision
                surface.trackEdit(id: id, revision: revision)
            } else if isViewLoaded {
                presentActiveDocument()
            }

        case let .documentSaved(id, _, languageChanged) where languageChanged:
            surface.resetSyntax(for: id)
            guard id == boundDocumentID, let document = documents.document(id: id) else { return }
            renderer.setSyntaxEngine(RegexSyntaxEngine.cached(for: document.language))
            rehighlightAll()

        default:
            break
        }
    }

    private func presentActiveDocument() {
        let document = documents.activeDocument
        guard document?.id != boundDocumentID || document?.revision != boundRevision else { return }

        captureViewport()
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        highlightWorkItem?.cancel()
        scrollHighlightItem?.cancel()
        suppressTextChange = true
        exitMultiEdit()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        boundDocumentID = document?.id
        boundRevision = document?.revision ?? 0
        let paragraph = textView.defaultParagraphStyle ?? .default
        let storage = document.map { surface.storage(for: $0, paragraph: paragraph) } ?? NSTextStorage()
        textView.textStorage?.delegate = nil
        textView.layoutManager?.replaceTextStorage(storage)
        storage.delegate = self
        textView.isEditable = document != nil
        renderer.setSyntaxEngine(RegexSyntaxEngine.cached(for: document?.language ?? .plainText))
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
        guard let ts = textView.textStorage, ts.length > 0 else { return }
        let visible = visibleCharacterRange()
        guard visible.length > 0 else { return }

        let buffer = 3000
        let start = max(0, visible.location - buffer)
        let end = min(ts.length, NSMaxRange(visible) + buffer)
        let range = NSRange(location: start, length: end - start)

        renderer.render(in: ts, range: range)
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
        guard let ts = textView.textStorage, ts.length > 0 else { return }
        if ts.length > Self.fullHighlightThreshold {
            highlightVisible()
            return
        }
        renderer.render(in: ts, range: NSRange(location: 0, length: ts.length))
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
        surface.updateCoordinates(for: id, text: textStorage.string, editedRange: editedRange, delta: delta)
    }

    package func textDidChange(_ n: Notification) {
        guard !suppressTextChange else { return }
        publishTextChange()

        if let storage = textView.textStorage, storage.length > 0 {
            let range: NSRange
            if documents.activeDocument?.language == .markdown {
                range = visibleCharacterRange()
            } else {
                let text = textView.string as NSString
                range = text.lineRange(for: NSRange(
                    location: min(textView.selectedRange().location, text.length), length: 0))
            }
            renderer.render(in: storage, range: range)
        }
    }

    func publishTextChange() {
        guard let id = boundDocumentID else { return }
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        pendingEditRevision = boundRevision + 1
        documents.updateContent(id: id, content: textView.string)
        pendingEditRevision = nil
        lineNumbers?.needsDisplay = true
        emitCursor()
    }

    package func textViewDidChangeSelection(_ n: Notification) {
        lineNumbers?.needsDisplay = true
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
        rehighlightAll()
        return ranges.count
    }

    package func matchCount(_ text: String, caseSensitive: Bool = false) -> Int {
        allRanges(text, caseSensitive: caseSensitive).count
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
        textView.setSelectedRange(NSRange(location: range.location, length: 0))
        textView.scrollRangeToVisible(range)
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
        let selection = NSRange(location: lineRange.location + range.location, length: range.length)
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        exitMultiEdit()
        textView.setSelectedRange(selection)
        textView.scrollRangeToVisible(selection)
        focus()
        return true
    }
}
