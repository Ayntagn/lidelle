import AppKit
import LiteEditCore
import LiteEditSyntax

/// Owns the TextKit and syntax state for the window's open documents. A pane
/// joins this registry without sharing its layout, selection, or scroll view.
@MainActor
package final class EditorPresentationRegistry {
    private static let inactiveSyntaxBytesPerDocument = 4 * 1_024 * 1_024
    private static let inactiveSyntaxBudget = 8 * 1_024 * 1_024

    fileprivate let documents: DocumentStore
    private let events: EventBus
    private var subscription: EventBus.Token?
    private var fontObservation: NSObjectProtocol?
    private var presentations: [DocumentID: DocumentPresentation] = [:]
    // Copy-on-write model text lets a disk reload rebase saved viewports even
    // after the inactive tab's TextKit storage was evicted.
    private var evictedText: [DocumentID: (revision: Int, content: String)] = [:]
    private var lastAccessedSequence: [DocumentID: UInt64] = [:]
    private var accessSequence: UInt64 = 0
    private let editors = NSHashTable<EditorViewController>.weakObjects()
    private var diagnostics: [DocumentID: (Int, [EditorDiagnostic])] = [:]
    private var hints: [DocumentID: (Int, [EditorInlayHint])] = [:]

    package init(documents: DocumentStore, events: EventBus, themeManager: ThemeManager? = nil) {
        self.documents = documents
        self.events = events
        subscription = events.subscribe { [weak self] in self?.handle($0) }
        if let themeManager {
            fontObservation = NotificationCenter.default.addObserver(
                forName: ThemeManager.editorFontDidChangeNotification, object: themeManager, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyFontSize() }
            }
        }
    }

    deinit {
        if let fontObservation { NotificationCenter.default.removeObserver(fontObservation) }
        if let subscription {
            Task { @MainActor [events] in events.unsubscribe(subscription) }
        }
    }

    func register(_ editor: EditorViewController) {
        editors.add(editor)
    }

    fileprivate var liveEditors: [EditorViewController] { editors.allObjects }

    func presentation(for document: Document, textSettings: EditorTextSettings = EditorTextSettings(),
                      palette: ThemePalette? = nil) -> DocumentPresentation {
        recordAccess(to: document.id)
        if let presentation = presentations[document.id] { return presentation }
        evictedText[document.id] = nil
        let presentation = DocumentPresentation(document, textSettings: textSettings, registry: self, palette: palette)
        presentations[document.id] = presentation
        return presentation
    }

    package func trimInactivePresentations(keepingRecentInactive: Int = 1) {
        let attached = Set(liveEditors.compactMap(\.presentedDocumentID))
        let inactive = presentations.keys.filter { !attached.contains($0) }.sorted {
            lastAccessedSequence[$0, default: 0] > lastAccessedSequence[$1, default: 0]
        }
        let syntaxLimit = max(0, keepingRecentInactive)
        let storageLimit = syntaxLimit == 0 ? 0 : max(4, syntaxLimit)
        var cleanCount = 0
        var retainedSyntaxBytes = 0
        for (index, id) in inactive.enumerated() {
            guard let presentation = presentations[id] else { continue }
            if index >= syntaxLimit {
                presentation.hibernateSyntax()
            } else {
                let bytes = presentation.estimatedRetainedSyntaxBytes
                if bytes > Self.inactiveSyntaxBytesPerDocument || bytes > Self.inactiveSyntaxBudget - retainedSyntaxBytes {
                    presentation.hibernateSyntax()
                } else {
                    retainedSyntaxBytes += bytes
                }
            }
            if presentation.canEvictStorage {
                cleanCount += 1
                if cleanCount > storageLimit {
                    evictedText[id] = (presentation.document.revision, presentation.document.content)
                    removePresentation(for: id)
                }
            }
        }
    }

    private func applyFontSize() {
        let editors = liveEditors
        let viewports = editors.map { $0.viewportBeforeFontChange() }
        for presentation in presentations.values { presentation.applyFontSize() }
        for (editor, viewport) in zip(editors, viewports) {
            if let snapshot = editor.documentPresentation, snapshot !== presentations[snapshot.document.id] {
                snapshot.applyFontSize()
            }
            editor.applyFontSize(restoring: viewport)
        }
    }

    package func releaseTransientMemory() {
        trimInactivePresentations(keepingRecentInactive: 0)
        for presentation in presentations.values { presentation.storage.releaseTextSnapshot() }
        for editor in liveEditors {
            editor.documentPresentation?.storage.releaseTextSnapshot()
            editor.inlinePredictionTabs = nil
        }
    }

    private func recordAccess(to id: DocumentID) {
        accessSequence += 1
        lastAccessedSequence[id] = accessSequence
    }

    private func removePresentation(for id: DocumentID) {
        lastAccessedSequence[id] = nil
        presentations.removeValue(forKey: id)?.close()
    }

    @discardableResult
    package func applyTextEdits(
        _ edits: [EditorTextEdit], to id: DocumentID, revision: Int, actionName: String
    ) -> Bool {
        guard let document = documents.document(id: id), document.revision == revision,
              document.isContentLoaded, !document.isStreaming, !document.isAssetPlaceholder else { return false }
        defer { trimInactivePresentations() }
        return presentation(for: document).apply(edits, revision: revision, actionName: actionName)
    }

    /// Validate every presentation before mutating storage. Distribute the store
    /// changes after every TextKit transaction and its inverse have been registered.
    package func applyTextEditGroups(_ groups: [EditorTextEditGroup], actionName: String) -> Bool {
        // Keep presentations stable until the full edit and its inverse have
        // been installed, including edits to documents with no attached pane.
        defer { trimInactivePresentations() }
        var seen: Set<DocumentID> = []
        var prepared: [(DocumentPresentation, [EditorTextEdit])] = []
        for group in groups {
            guard seen.insert(group.documentID).inserted,
                  let document = documents.document(id: group.documentID), document.revision == group.revision,
                  document.isContentLoaded, !document.isStreaming, !document.isAssetPlaceholder,
                  documents.hasUncommittedInput?(document.id) != true else { return false }
            let presentation = presentation(for: document)
            guard let edits = presentation.validatedEdits(group.edits, revision: group.revision) else { return false }
            prepared.append((presentation, edits))
        }
        documents.withDeferredEvents {
            for (presentation, edits) in prepared {
                presentation.applyValidatedEdits(edits, actionName: actionName)
            }
        }
        return true
    }

    func setDiagnostics(_ values: [EditorDiagnostic], for id: DocumentID, revision: Int) {
        guard let document = documents.document(id: id), document.revision == revision else { return }
        let length = document.content.utf16.count
        diagnostics[id] = (revision, values.filter { $0.range.fitsUTF16(in: length) })
        refreshDecorations(for: id)
    }

    func setInlayHints(_ values: [EditorInlayHint], for id: DocumentID, revision: Int) {
        guard let document = documents.document(id: id), document.revision == revision else { return }
        let length = document.content.utf16.count
        hints[id] = (revision, values.filter { (0...length).contains($0.utf16Offset) && !$0.label.isEmpty })
        refreshDecorations(for: id)
    }

    func languageDecorations(for document: Document?) -> ([EditorDiagnostic], [EditorInlayHint]) {
        guard let document else { return ([], []) }
        let diagnostic = diagnostics[document.id]
        let hint = hints[document.id]
        return (diagnostic?.0 == document.revision ? diagnostic?.1 ?? [] : [],
                hint?.0 == document.revision ? hint?.1 ?? [] : [])
    }

    func setSemanticTokens(_ tokens: [SemanticTokenSpan], for id: DocumentID, revision: Int, language: DocumentLanguage) {
        guard let document = documents.document(id: id), document.revision == revision, document.language == language else {
            return
        }
        presentations[id]?.setSemanticTokens(tokens)
    }

    private func refreshDecorations(for id: DocumentID) {
        for editor in liveEditors where editor.documentPresentation?.document.id == id {
            editor.refreshLanguageDecorations()
        }
    }

    fileprivate func rebaseViewports(for document: Document, from revision: Int, through edits: [EditorTextEdit],
                                     in text: NSString) {
        for editor in liveEditors {
            editor.rebaseCachedViewport(for: document.id, through: edits, in: text)
            editor.onExplicitDocumentEdit?(document, revision, edits)
        }
    }

    private func handle(_ event: EditorEvent) {
        switch event {
        case let .activeDocumentChanged(id?):
            if liveEditors.contains(where: { $0.presentedDocumentID == id }) {
                recordAccess(to: id)
                trimInactivePresentations()
            }
        case let .documentContentChanged(id, revision):
            guard let document = documents.document(id: id), document.revision == revision else { return }
            if diagnostics[id]?.0 != revision { diagnostics[id] = nil }
            if hints[id]?.0 != revision { hints[id] = nil }
            if let presentation = presentations[id] {
                presentation.synchronize(with: document)
            } else if let previous = evictedText[id], previous.revision != revision {
                evictedText[id] = (revision, document.content)
                let text = document.content as NSString
                let edits = EditorTextEdit.difference(from: previous.content as NSString, to: text).map { [$0] } ?? []
                rebaseViewports(for: document, from: previous.revision, through: edits, in: text)
            }
        case let .documentSaved(id, _, languageChanged):
            if let document = documents.document(id: id) {
                if languageChanged { invalidateDecorations(for: id) }
                presentations[id]?.updateMetadata(document)
            }
        case let .documentLanguageChanged(id), let .documentFileURLChanged(id):
            if let document = documents.document(id: id) {
                invalidateDecorations(for: id)
                presentations[id]?.updateMetadata(document)
            }
        case let .documentClosed(id):
            invalidateDecorations(for: id)
            evictedText[id] = nil
            removePresentation(for: id)
        default:
            break
        }
    }

    private func invalidateDecorations(for id: DocumentID) {
        diagnostics[id] = nil
        hints[id] = nil
    }
}

@MainActor
final class DocumentPresentation: NSObject, @preconcurrency NSTextStorageDelegate {
    private(set) var document: Document
    let storage: EditorTextStorage
    let undo = DocumentUndoManager()
    let syntax = SyntaxService()
    private(set) var tabWidth: Int
    private(set) var paragraph: NSParagraphStyle
    private weak var registry: EditorPresentationRegistry?
    private var coordinateMap: TextCoordinateMap?
    private var publishing = false
    private var applying = false
    private var closed = false
    private var syntaxIsActive = false
    private var painted = IndexSet()
    private var pendingPaint = IndexSet()
    private var fallbackHighlight: DispatchWorkItem?
    private var allowsPendingFallback = false
    private var renderer: DecorationRenderer

    private struct CapturedViewport {
        weak var editor: EditorViewController?
        let state: EditorViewportState
    }

    private struct PendingEdit {
        weak var origin: EditorViewController?
        var viewports: [CapturedViewport] = []
        var edits: [EditorTextEdit]?
        var storageEdits: [SyntaxEdit] = []
        var originalLineCount: Int?

        var syntaxEdit: SyntaxEdit? { storageEdits.count == 1 ? storageEdits[0] : nil }
        var editCount: Int { storageEdits.count }
    }

    private final class UndoEntry {
        var edits: [EditorTextEdit]
        let actionName: String

        init(edits: [EditorTextEdit], actionName: String) {
            self.edits = edits
            self.actionName = actionName
        }
    }

    private var pending: PendingEdit?
    var hasPendingText: Bool { pending?.editCount ?? 0 > 0 }
    private weak var typingEditor: EditorViewController?
    private weak var typingUndo: UndoEntry?
    private var typingTime = TimeInterval.zero

    init(_ document: Document, textSettings: EditorTextSettings, registry: EditorPresentationRegistry,
         palette: ThemePalette?) {
        self.document = document
        self.tabWidth = textSettings.tabWidth
        self.paragraph = textSettings.paragraph
        self.registry = registry
        renderer = DecorationRenderer(palette: palette)
        storage = EditorTextStorage(document.content, attributes: [
            .font: Theme.editorFont, .foregroundColor: palette?.foreground ?? Theme.foreground, .paragraphStyle: paragraph,
        ])
        super.init()
        storage.delegate = self
    }

    private var attachedEditors: [EditorViewController] {
        registry?.liveEditors.filter { $0.documentPresentation === self } ?? []
    }

    var canEvictStorage: Bool {
        !document.isModified && !undo.canUndo && !undo.canRedo && !hasPendingText && !publishing && !applying
    }

    var estimatedRetainedSyntaxBytes: Int { syntax.estimatedRetainedBytes(for: document) }

    func activateSyntax() {
        guard !closed, !syntaxIsActive else { return }
        syntaxIsActive = true
        updateSyntax()
    }

    func hibernateSyntax() {
        fallbackHighlight?.cancel()
        fallbackHighlight = nil
        if syntaxIsActive {
            syntaxIsActive = false
            syntax.invalidate(document.id)
        }
        coordinateMap = nil
        storage.releaseTextSnapshot()
        painted.removeAll()
        pendingPaint.removeAll()
    }

    func applyFontSize() {
        paragraph = EditorTextSettings(tabWidth: tabWidth).paragraph
        if storage.length > 0 {
            storage.addAttributes([.font: Theme.editorFont, .paragraphStyle: paragraph],
                                  range: NSRange(location: 0, length: storage.length))
        }
    }

    func applyPalette(_ palette: ThemePalette?) {
        guard renderer.palette !== palette else { return }
        renderer.palette = palette
        painted.removeAll()
        highlightVisible()
    }

    func setTabWidth(from settings: EditorTextSettings) {
        guard settings.tabWidth != tabWidth else { return }
        tabWidth = settings.tabWidth
        paragraph = settings.paragraph
        if storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        }
        for editor in attachedEditors { editor.synchronizeParagraph() }
    }

    func coordinates() -> TextCoordinateMap {
        if let coordinateMap { return coordinateMap }
        let map = TextCoordinateMap(storage.string)
        coordinateMap = map
        return map
    }

    @discardableResult
    func prepareEdit(origin: EditorViewController?, proposed edits: [EditorTextEdit]? = nil) -> Bool {
        guard !closed else { return false }
        if let pending, pending.editCount > 0 { return pending.origin === origin }
        let editors = attachedEditors
        let editRanges = edits?.map(\.range)
        for editor in editors {
            editor.prepareViewportAidsForEdit(at: edits?.count == 1 ? edits?.first?.range.location : nil)
            if let editRanges, editor.paneFolds.hasHiddenText {
                editor.paneFolds.unfold(intersecting: editRanges, in: editor.textView, includingBoundary: true)
            }
        }
        let viewports = editors.compactMap { editor -> CapturedViewport? in
            guard editor !== origin, let state = editor.viewportForMutation() else { return nil }
            return CapturedViewport(editor: editor, state: state)
        }
        pending = PendingEdit(origin: origin, viewports: viewports, edits: edits)
        return true
    }

    func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters), !closed else { return }
        let oldLength = editedRange.length - delta
        let oldLineCount = coordinateMap?.lineCount
        let start = coordinateMap?.lfPosition(atUTF16Offset: editedRange.location)
        let oldEnd = coordinateMap?.lfPosition(atUTF16Offset: NSMaxRange(editedRange) - delta)
        coordinateMap?.update(textStorage.string, editedRange: editedRange, changeInLength: delta)
        let newEnd = coordinateMap?.lfPosition(atUTF16Offset: NSMaxRange(editedRange))
        let points: SyntaxEdit.Points?
        if let start, let oldEnd, let newEnd {
            points = SyntaxEdit.Points(start: start, oldEnd: oldEnd, newEnd: newEnd)
        } else {
            points = nil
        }

        if pending == nil { pending = PendingEdit(origin: nil) }
        if pending?.editCount == 0 { pending?.originalLineCount = oldLineCount }
        pending?.storageEdits.append(SyntaxEdit(oldRange: NSRange(location: editedRange.location, length: oldLength),
                                               newRange: editedRange, points: points))
    }

    func finishNativeEdit(from editor: EditorViewController) {
        guard !applying, pending?.origin == nil || pending?.origin === editor else { return }
        finishEdit(actionName: "Edit", typing: editor.isTypingInsertion ? editor : nil)
    }

    private func finishEdit(actionName: String, typing: EditorViewController? = nil) {
        guard let pending, pending.editCount > 0, let registry, !closed else { return }
        self.pending = nil
        let base = document
        let previous = base.content as NSString
        let current = storage.string as NSString
        let edits = editsForTransaction(pending, previous: previous, current: current)
        guard !edits.isEmpty else {
            for editor in attachedEditors { editor.rebaseBracketDecorations(through: pending.storageEdits) }
            pending.origin?.finishDocumentEdit()
            for editor in attachedEditors where editor !== pending.origin { editor.syntaxViewportChanged() }
            painted.removeAll()
            highlightVisible()
            return
        }
        let inverse = Self.invert(edits, in: previous)
        publishing = true
        let committed = registry.documents.updateContent(id: base.id, content: storage.string, baseRevision: base.revision)
        publishing = false
        guard let updated = registry.documents.document(id: base.id) else { return }
        // EventBus can deliver another producer's revision before returning
        // from updateContent. Its content wins over the local transaction.
        guard committed, updated.revision == base.revision + 1 else {
            document = base
            synchronize(with: updated, force: true)
            return
        }

        document = updated
        registerUndo(inverse, actionName: actionName, typing: typing)
        completeChange(pending, edits: edits, baseRevision: base.revision)
    }

    private func editsForTransaction(_ pending: PendingEdit, previous: NSString, current: NSString) -> [EditorTextEdit] {
        if let edits = pending.edits, pending.editCount == 1,
           let ordered = EditorTextEdit.ordered(edits, in: previous), !ordered.isEmpty {
            // AppKit can normalize proposed input. Preserve exact disjoint edits
            // when the resulting lengths and replacements match its proposal.
            var delta = 0
            let valid = ordered.allSatisfy { edit in
                let inserted = NSRange(location: edit.range.location + delta, length: edit.newText.utf16.count)
                delta += inserted.length - edit.range.length
                return inserted.fitsUTF16(in: current.length)
                    && current.substring(with: inserted).utf16.elementsEqual(edit.newText.utf16)
            }
            if valid, previous.length + delta == current.length { return ordered }
        }
        if let edit = pending.syntaxEdit, edit.oldRange.fitsUTF16(in: previous.length),
           edit.newRange.fitsUTF16(in: current.length) {
            let replacement = current.substring(with: edit.newRange)
            guard !previous.substring(with: edit.oldRange).utf16.elementsEqual(replacement.utf16) else { return [] }
            return [EditorTextEdit(range: edit.oldRange, newText: replacement)]
        }
        return EditorTextEdit.difference(from: previous, to: current).map { [$0] } ?? []
    }

    func synchronize(with updated: Document, force: Bool = false) {
        guard !publishing, force || updated.revision != document.revision else { return }
        let canRebasePaint = !force && !hasPendingText

        // A disk reload or external producer invalidates incompatible inverse edits.
        undo.removeAllActions(withTarget: self)
        breakUndoCoalescing()
        applying = true
        for editor in attachedEditors { editor.finishMarkedText() }
        defer { applying = false }

        let baseRevision = document.revision
        let current = updated.content as NSString
        let committed = EditorTextEdit.difference(from: document.content as NSString, to: current).map { [$0] } ?? []
        let live = EditorTextEdit.difference(from: storage.string as NSString, to: current)
        pending = nil
        prepareEdit(origin: nil)
        if let live { replaceCharacters(with: live) }
        let changedLanguage = document.language != updated.language || document.usesTSXGrammar != updated.usesTSXGrammar
        document = updated
        if let pending {
            self.pending = nil
            completeChange(pending, edits: live.map { [$0] } ?? [], baseRevision: baseRevision,
                           rebasingCachedWith: committed, rebasePaint: canRebasePaint && !changedLanguage,
                           resetSyntaxAids: changedLanguage)
        }
    }

    func updateMetadata(_ updated: Document) {
        let changedLanguage = document.language != updated.language || document.usesTSXGrammar != updated.usesTSXGrammar
        document = updated
        for editor in attachedEditors { editor.refreshEditorConfig() }
        guard changedLanguage else { return }
        if storage.length > 0 {
            storage.addAttribute(.foregroundColor, value: renderer.palette?.foreground ?? Theme.foreground,
                                 range: NSRange(location: 0, length: storage.length))
        }
        updateSyntax()
        for editor in attachedEditors {
            editor.resetSyntaxViewportAids()
            editor.refreshLanguageDecorations()
            editor.syntaxViewportChanged()
        }
        highlightVisible()
    }

    func close() {
        closed = true
        pending = nil
        undo.removeAllActions(withTarget: self)
        hibernateSyntax()
        for editor in attachedEditors { editor.detachDocument() }
    }

    private func completeChange(
        _ pending: PendingEdit, edits: [EditorTextEdit], baseRevision: Int,
        rebasingCachedWith committed: [EditorTextEdit]? = nil, rebasePaint: Bool = true,
        resetSyntaxAids: Bool = false
    ) {
        let editors = attachedEditors
        // NSTextStorage can expand its notification range to cover an entire
        // paragraph while fixing attributes. The validated transaction describes
        // the character changes, in original coordinates.
        let bracketEdits = edits.reversed().map { edit in
            SyntaxEdit(oldRange: edit.range,
                       newRange: NSRange(location: edit.range.location, length: edit.newText.utf16.count))
        }
        for editor in editors {
            editor.rebaseBracketDecorations(through: bracketEdits)
            if resetSyntaxAids { editor.resetSyntaxViewportAids() }
        }
        let syntaxEdit = rebasePaint ? pending.syntaxEdit : nil
        let semanticDamage = updateSyntax(edit: syntaxEdit)
        let text = storage.string as NSString
        registry?.rebaseViewports(for: document, from: baseRevision, through: committed ?? edits, in: text)
        for viewport in pending.viewports {
            guard let editor = viewport.editor, editor.documentPresentation === self else { continue }
            var state = viewport.state
            state.rebase(through: edits, in: text)
            editor.restoreViewportAfterMutation(state)
        }
        let lineCountChanged = pending.originalLineCount == nil || pending.originalLineCount != coordinateMap?.lineCount
        for editor in editors where editor.documentPresentation === self {
            editor.finishDocumentEdit(editedRange: pending.syntaxEdit?.newRange, lineCountChanged: lineCountChanged)
        }

        if syntax.shouldHoldTreeSitterColors(for: document) {
            scheduleFallbackHighlight()
        } else if let edit = syntaxEdit, document.language != .markdown {
            highlightVisible(damage: [edit.newRange] + (semanticDamage.map { [$0] } ?? []))
        } else {
            highlightVisible()
        }
    }

    @discardableResult
    func apply(_ edits: [EditorTextEdit], revision: Int, actionName: String) -> Bool {
        guard let edits = validatedEdits(edits, revision: revision) else { return false }
        guard !edits.isEmpty else { return true }
        applyValidatedEdits(edits, actionName: actionName)
        return document.revision != revision
    }

    func validatedEdits(_ edits: [EditorTextEdit], revision: Int) -> [EditorTextEdit]? {
        guard !closed, document.revision == revision, !hasPendingText else { return nil }
        return EditorTextEdit.ordered(edits, in: storage.string as NSString)
    }

    func applyValidatedEdits(_ edits: [EditorTextEdit], actionName: String) {
        guard !edits.isEmpty else { return }
        prepareEdit(origin: nil, proposed: edits)
        applying = true
        storage.beginEditing()
        for edit in edits.reversed() { replaceCharacters(with: edit) }
        storage.endEditing()
        applying = false
        finishEdit(actionName: actionName)
    }

    private func replaceCharacters(with edit: EditorTextEdit) {
        guard storage.length == 0, !edit.newText.isEmpty else {
            storage.replaceCharacters(in: edit.range, with: edit.newText)
            return
        }
        let inserted = NSAttributedString(string: edit.newText, attributes: [
            .font: Theme.editorFont, .foregroundColor: renderer.palette?.foreground ?? Theme.foreground,
            .paragraphStyle: paragraph,
        ])
        storage.replaceCharacters(in: edit.range, with: inserted)
    }

    func breakUndoCoalescing(for editor: EditorViewController? = nil) {
        guard editor == nil || typingEditor === editor else { return }
        typingEditor = nil
        typingUndo = nil
    }

    private func registerUndo(_ edits: [EditorTextEdit], actionName: String, typing: EditorViewController?) {
        let time = ProcessInfo.processInfo.systemUptime
        let isInsertion = edits.count == 1 && edits[0].newText.isEmpty
        if let typing, isInsertion, typingEditor === typing, let entry = typingUndo,
           time - typingTime < 1, NSMaxRange(entry.edits[0].range) == edits[0].range.location,
           !undo.isUndoing, !undo.isRedoing {
            entry.edits[0] = EditorTextEdit(range: NSUnionRange(entry.edits[0].range, edits[0].range), newText: "")
            typingTime = time
            return
        }

        breakUndoCoalescing()
        let entry = UndoEntry(edits: edits, actionName: actionName)
        let isNewGroup = !undo.isUndoing && !undo.isRedoing
        undo.withRegistration {
            if isNewGroup { undo.beginUndoGrouping() }
            undo.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.undo.disableUndoRegistration()
                    defer { target.undo.enableUndoRegistration() }
                    target.apply(entry.edits, revision: target.document.revision, actionName: entry.actionName)
                }
            }
            undo.setActionName(actionName)
            if isNewGroup { undo.endUndoGrouping() }
        }
        if let typing, isInsertion, isNewGroup {
            typingEditor = typing
            typingUndo = entry
            typingTime = time
        }
    }

    private static func invert(_ edits: [EditorTextEdit], in previous: NSString) -> [EditorTextEdit] {
        var delta = 0
        return edits.map { edit in
            let insertedLength = edit.newText.utf16.count
            let inverse = EditorTextEdit(range: NSRange(location: edit.range.location + delta, length: insertedLength),
                                         newText: previous.substring(with: edit.range))
            delta += insertedLength - edit.range.length
            return inverse
        }
    }

    @discardableResult
    private func updateSyntax(edit: SyntaxEdit? = nil) -> NSRange? {
        guard syntaxIsActive else { return nil }
        fallbackHighlight?.cancel()
        fallbackHighlight = nil
        allowsPendingFallback = false
        pendingPaint.removeAll()
        if let edit {
            let start = edit.oldRange.location
            let end = NSMaxRange(edit.oldRange)
            let delta = edit.newRange.length - edit.oldRange.length
            var rebased = IndexSet()
            for range in painted.rangeView {
                if range.lowerBound < start {
                    rebased.insert(integersIn: range.lowerBound..<min(range.upperBound, start))
                }
                if range.upperBound > end {
                    rebased.insert(integersIn: (max(range.lowerBound, end) + delta)..<(range.upperBound + delta))
                }
            }
            painted = rebased
            painted.subtract(coverage(of: [edit.newRange]))
        } else {
            painted.removeAll()
        }
        let semanticDamage = syntax.update(document, edit: edit, onFoldRegions: { [weak self] in
            guard let self else { return }
            let editors = self.attachedEditors
            if editors.isEmpty { self.registry?.trimInactivePresentations() }
            else { editors.forEach { $0.syntaxViewportChanged() } }
        }) { [weak self] damage in
            self?.treeSitterReady(damage: damage)
        }
        if let semanticDamage { painted.subtract(coverage(of: [semanticDamage])) }
        if attachedEditors.isEmpty { registry?.trimInactivePresentations() }
        return semanticDamage
    }

    func highlight(_ requestedRange: NSRange) {
        guard !closed, pending?.editCount ?? 0 == 0, requestedRange.fitsUTF16(in: storage.length),
              storage.length > 0, allowsPendingFallback || !syntax.shouldHoldTreeSitterColors(for: document) else { return }
        let range = (storage.string as NSString).lineRange(for: requestedRange)
        var requested = IndexSet(integersIn: range.location..<NSMaxRange(range))
        requested.subtract(painted)
        requested.subtract(pendingPaint)
        for coverage in requested.rangeView {
            let range = NSRange(coverage)
            let batch = syntax.highlights(for: document, in: range)
            guard batch.range.length > 0 else { continue }
            renderer.render(in: storage, highlights: batch)
            painted.insert(integersIn: batch.range.location..<NSMaxRange(batch.range))
        }
    }

    private func visibleRanges(damage: [NSRange]? = nil) -> IndexSet {
        var visible = IndexSet()
        for editor in attachedEditors {
            for range in editor.currentHighlightTargets() {
                visible.insert(integersIn: range.location..<NSMaxRange(range))
            }
        }
        guard let damage else { return visible }
        return visible.intersection(coverage(of: damage))
    }

    private func coverage(of ranges: [NSRange]) -> IndexSet {
        let text = storage.string as NSString
        var coverage = IndexSet()
        for range in ranges where range.fitsUTF16(in: text.length) {
            let aligned = text.lineRange(for: range)
            coverage.insert(integersIn: aligned.location..<NSMaxRange(aligned))
        }
        return coverage
    }

    private func highlightVisible(damage: [NSRange]? = nil) {
        for range in visibleRanges(damage: damage).rangeView { highlight(NSRange(range)) }
    }

    private func scheduleFallbackHighlight() {
        let revision = document.revision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.document.revision == revision,
                  self.syntax.shouldHoldTreeSitterColors(for: self.document) else { return }
            self.fallbackHighlight = nil
            self.allowsPendingFallback = true
            self.highlightVisible()
        }
        fallbackHighlight = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func treeSitterReady(damage: [NSRange]) {
        guard !closed, syntaxIsActive, pending?.editCount ?? 0 == 0 else { return }
        fallbackHighlight?.cancel()
        fallbackHighlight = nil
        let editors = attachedEditors
        guard !editors.isEmpty else {
            registry?.trimInactivePresentations()
            syntax.acknowledgeTreeSitterHighlights(for: document)
            return
        }
        let document = self.document
        for editor in editors {
            editor.syntaxViewportChanged()
            editor.onSyntaxDocumentChanged?()
        }
        let invalidated = coverage(of: damage)
        painted.subtract(invalidated)
        let visibleDamage = visibleRanges().intersection(invalidated)
        guard !visibleDamage.isEmpty else {
            syntax.acknowledgeTreeSitterHighlights(for: document)
            return
        }
        pendingPaint.formUnion(visibleDamage)
        syntax.prepareTreeSitterHighlights(for: document, ranges: visibleDamage.rangeView.map(NSRange.init)) { [weak self] batches in
            guard let self else { return }
            self.pendingPaint.subtract(visibleDamage)
            guard !self.closed, self.pending?.editCount ?? 0 == 0 else { return }
            let visible = self.visibleRanges()
            for batch in batches {
                let requested = IndexSet(integersIn: batch.range.location..<NSMaxRange(batch.range))
                for range in requested.intersection(visible).subtracting(self.painted).rangeView {
                    self.renderer.render(in: self.storage, highlights: batch, within: NSRange(range))
                    self.painted.insert(integersIn: range)
                }
            }
            self.syntax.acknowledgeTreeSitterHighlights(for: document)
        }
    }

    func setSemanticTokens(_ tokens: [SemanticTokenSpan]) {
        guard let damage = syntax.setSemanticTokens(tokens, for: document) else { return }
        painted.subtract(coverage(of: [damage]))
        if attachedEditors.isEmpty { registry?.trimInactivePresentations() }
        else { highlightVisible(damage: [damage]) }
    }

    func setDecorationProvider(_ provider: (any EditorDecorationProvider)?, for layer: EditorDecorationLayer) {
        renderer.setProvider(provider, for: layer)
        painted.removeAll()
        highlightVisible()
    }
}


/// AppKit may register edits on the view's undo manager even with allowsUndo
/// disabled. Open registration only for document transactions and their inverses.
final class DocumentUndoManager: UndoManager {
    override init() {
        super.init()
        groupsByEvent = false
        disableUndoRegistration()
    }

    override func undo() { withRegistration { super.undo() } }
    override func redo() { withRegistration { super.redo() } }

    func withRegistration(_ operation: () -> Void) {
        let enablesRegistration = !isUndoRegistrationEnabled
        if enablesRegistration { enableUndoRegistration() }
        defer { if enablesRegistration { disableUndoRegistration() } }
        operation()
    }
}
