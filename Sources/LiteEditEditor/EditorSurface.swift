import AppKit
import LiteEditCore

struct EditorViewportState {
    var caretOffset = 0
    var scrollOrigin: NSPoint = .zero
}

@MainActor
final class EditorSurface {
    private struct Presentation {
        let storage: NSTextStorage
        var revision: Int
        var paragraph: NSParagraphStyle
        var coordinates: TextCoordinateMap?
    }

    private var presentations: [DocumentID: Presentation] = [:]
    private var viewports: [DocumentID: EditorViewportState] = [:]
    private var undoManagers: [DocumentID: UndoManager] = [:]

    func storage(for document: Document, paragraph: NSParagraphStyle) -> NSTextStorage {
        if let cached = presentations[document.id], cached.revision == document.revision {
            applyParagraphStyle(paragraph, to: document.id)
            return cached.storage
        }

        let storage = NSTextStorage(string: document.content, attributes: [
            .font: Theme.editorFont,
            .foregroundColor: Theme.foreground,
            .paragraphStyle: paragraph,
        ])
        presentations[document.id] = Presentation(storage: storage, revision: document.revision, paragraph: paragraph)
        undoManagers[document.id]?.removeAllActions()
        return storage
    }

    func applyParagraphStyle(_ paragraph: NSParagraphStyle, to id: DocumentID) {
        guard let presentation = presentations[id], presentation.paragraph != paragraph else { return }
        presentations[id]?.paragraph = paragraph
        let storage = presentation.storage
        if storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        }
    }

    func resetSyntax(for id: DocumentID) {
        guard let storage = presentations[id]?.storage, storage.length > 0 else { return }
        storage.addAttribute(.foregroundColor, value: Theme.foreground,
                             range: NSRange(location: 0, length: storage.length))
    }

    func trackEdit(id: DocumentID, revision: Int) {
        presentations[id]?.revision = revision
    }

    func coordinates(for id: DocumentID, text: String) -> TextCoordinateMap {
        if let cached = presentations[id]?.coordinates { return cached }
        let map = TextCoordinateMap(text)
        presentations[id]?.coordinates = map
        return map
    }

    func updateCoordinates(for id: DocumentID, text: String, editedRange: NSRange, delta: Int) {
        presentations[id]?.coordinates?.update(text, editedRange: editedRange, changeInLength: delta)
    }

    func lfPosition(for id: DocumentID, at offset: Int) -> TextPosition? {
        presentations[id]?.coordinates?.lfPosition(atUTF16Offset: offset)
    }

    func captureViewport(for id: DocumentID, textView: NSTextView, scrollView: NSScrollView) {
        viewports[id] = EditorViewportState(caretOffset: textView.selectedRange().location,
                                           scrollOrigin: scrollView.contentView.bounds.origin)
    }

    func caretOffset(for id: DocumentID) -> Int {
        viewports[id]?.caretOffset ?? 0
    }

    func setCaretOffset(_ offset: Int, for id: DocumentID) {
        viewports[id, default: EditorViewportState()].caretOffset = offset
    }

    func restoreViewport(for id: DocumentID, textView: NSTextView, scrollView: NSScrollView) {
        let state = viewports[id] ?? EditorViewportState()
        let text = textView.string as NSString
        let offset = TextCoordinateMap.clampToCharacterBoundary(state.caretOffset, in: text)
        let caret = NSRange(location: offset, length: 0)

        if let manager = textView.layoutManager, let container = textView.textContainer {
            if text.length > 0 {
                let character = min(offset, text.length - 1)
                manager.ensureLayout(forCharacterRange: NSRange(location: character, length: 1))
            }
            if state.scrollOrigin != .zero {
                // Lay out through the saved viewport, which may be far from the caret.
                let targetRect = NSRect(origin: state.scrollOrigin, size: scrollView.contentView.bounds.size)
                let origin = textView.textContainerOrigin
                manager.ensureLayout(forBoundingRect: targetRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
            }
        }

        textView.setSelectedRange(caret)
        scrollView.contentView.scroll(to: state.scrollOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if state.scrollOrigin == .zero {
            textView.scrollRangeToVisible(caret)
        }
    }

    func undoManager(for id: DocumentID) -> UndoManager {
        if let manager = undoManagers[id] { return manager }
        let manager = UndoManager()
        undoManagers[id] = manager
        return manager
    }

    func remove(_ id: DocumentID) {
        presentations[id] = nil
        viewports[id] = nil
        undoManagers[id] = nil
    }
}
