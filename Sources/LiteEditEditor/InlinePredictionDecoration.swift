import AppKit
import LiteEditCore

@MainActor
enum InlinePredictionDecoration {
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: Theme.editorFont,
        .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.55),
    ]

    static func drawing(_ prediction: InlinePrediction, in view: EditorTextView) -> (rect: NSRect, text: NSAttributedString)? {
        let offset = prediction.insertionOffset
        guard view.isEditable, !view.isComposing, view.selectedRange() == NSRange(location: offset, length: 0),
              offset > 0, let storage = view.textStorage, offset <= storage.length,
              let previous = view.anchorRect(atUTF16Offset: offset - 1, requiringViewportLayout: true) else { return nil }
        // The caret comes after the last identifier glyph. A newline glyph or
        // a wrapped trailing space may be laid out in a different fragment.
        let text = NSAttributedString(string: prediction.text, attributes: attributes)
        let size = text.size()
        let viewport = view.visibleRect
        let available = viewport.maxX - previous.maxX
        guard available >= min(size.width, Theme.editorFont.maximumAdvancement.width), previous.maxX >= viewport.minX
        else { return nil }
        let rect = NSRect(x: previous.maxX, y: previous.minY + (previous.height - size.height) / 2,
                          width: min(ceil(size.width), available), height: ceil(size.height))
        return rect.intersects(viewport) ? (rect, text) : nil
    }
}

extension EditorViewController {
    package var isInlinePredictionSuppressedByLanguageHelp: Bool {
        inlinePredictionCompletionVisible || inlinePredictionSignatureHelpVisible
    }

    package func setInlinePredictionCompletionVisible(_ visible: Bool) {
        inlinePredictionCompletionVisible = visible
        if visible { dismissInlinePrediction() }
    }

    package func setInlinePredictionSignatureHelpVisible(_ visible: Bool) {
        inlinePredictionSignatureHelpVisible = visible
        if visible { dismissInlinePrediction() }
    }

    @discardableResult
    func dismissInlinePrediction() -> Bool {
        inlinePredictionTabs?.discardDelivery()
        guard let input = textView as? EditorTextView, input.inlinePrediction != nil else { return false }
        input.inlinePrediction = nil
        return true
    }

    func handleInlinePredictionEscape() -> Bool {
        let visible = (textView as? EditorTextView)?.inlinePredictionDrawing() != nil
        dismissInlinePrediction()
        return visible
    }

    private func allowsInlinePrediction(in input: EditorTextView) -> Bool {
        input.isEditable && !input.isComposing && multiEditCursors.isEmpty &&
            input.selectedRanges.count == 1 && input.selectedRange().length == 0 &&
            !isInlinePredictionSuppressedByLanguageHelp && settings?.inlinePredictionEnabled != false
    }

    func updateInlinePrediction(afterTyping character: String) {
        inlinePredictionTabs?.discardDelivery()
        guard let input = textView as? EditorTextView, let document = boundDocument,
              allowsInlinePrediction(in: input) else { dismissInlinePrediction(); return }
        let offset = input.selectedRange().location
        if let previous = input.inlinePrediction, previous.documentID == document.id,
           previous.revision + 1 == document.revision, previous.insertionOffset + character.utf16.count == offset,
           previous.text.utf16.starts(with: character.utf16) {
            input.inlinePrediction = previous.consumingPrefix(character)
            return
        }

        let result = LocalPrefixPredictor.search(in: document, at: offset, openDocuments: openPredictionDocuments,
                                                 tabSamples: inlinePredictionTabs?.samples ?? [:],
                                                 allowsClosingDelimiters: false)
        input.inlinePrediction = result.prediction
        guard !result.unloadedTabs.isEmpty else { return }
        let lookup = inlinePredictionTabs ?? InlinePredictionTabLookup()
        inlinePredictionTabs = lookup
        let id = document.id
        let revision = document.revision
        lookup.load(result.unloadedTabs, at: offset) { [weak self, weak input] samples in
            guard let self, let input, let current = self.boundDocument, current.id == id, current.revision == revision,
                  self.allowsInlinePrediction(in: input), input.selectedRange().location == offset else { return }
            input.inlinePrediction = LocalPrefixPredictor.search(in: current, at: offset,
                                                                  openDocuments: self.openPredictionDocuments,
                                                                  tabSamples: samples, allowsClosingDelimiters: false).prediction
        }
    }

    func validateInlinePredictionSelection() {
        guard let input = textView as? EditorTextView,
              let offset = input.inlinePrediction?.insertionOffset ?? inlinePredictionTabs?.requestedOffset,
              !input.isTypingInsertion else { return }
        if !allowsInlinePrediction(in: input) || input.selectedRange().location != offset {
            dismissInlinePrediction()
        }
    }

    func acceptInlinePrediction(step: Bool) -> Bool {
        guard let input = textView as? EditorTextView, let document = boundDocument, let prediction = input.inlinePrediction,
              allowsInlinePrediction(in: input), prediction.documentID == document.id,
              prediction.revision == document.revision, input.inlinePredictionDrawing() != nil
        else { dismissInlinePrediction(); return false }
        let accepted = step ? prediction.nextWordSegment : prediction.text
        let edit = EditorTextEdit(range: NSRange(location: prediction.insertionOffset, length: 0), newText: accepted)
        guard !accepted.isEmpty, applyTextEdits([edit], to: document.id, revision: document.revision,
                                                 actionName: acceptPredictionActionName) else { return false }
        let target = prediction.insertionOffset + accepted.utf16.count
        input.setSelectedRange(NSRange(location: target, length: 0))
        revealRange(input.selectedRange())
        if step, boundDocument?.revision == document.revision + 1 {
            input.inlinePrediction = prediction.consumingPrefix(accepted)
        }
        return true
    }
}
