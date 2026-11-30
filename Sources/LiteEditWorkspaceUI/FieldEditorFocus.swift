import AppKit

/// A control owns the selection even though its window lends it the field editor.
@MainActor
package struct FieldEditorFocus {
    private weak var responder: NSView?
    private weak var editor: NSTextView?
    private let selection: NSRange?

    package static func control(in window: NSWindow) -> NSView? {
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            return editor.delegate as? NSView
        }
        return window.firstResponder as? NSView
    }

    package static func capture(in window: NSWindow, within root: NSView? = nil) -> Self? {
        guard let responder = control(in: window), root.map({ responder.isDescendant(of: $0) }) ?? true else {
            return nil
        }
        let input = window.firstResponder as? NSTextView
        return Self(responder: responder, editor: input, selection: input?.isFieldEditor == true ? input?.selectedRange() : nil)
    }

    package var isComposing: Bool {
        guard let responder, let editor, responder.window?.firstResponder === editor else { return false }
        if editor.isFieldEditor, (editor.delegate as? NSView) !== responder { return false }
        return editor.hasMarkedText()
    }

    func ownsCurrentFocus(in window: NSWindow) -> Bool {
        guard let responder else { return false }
        return responder.window === window && Self.control(in: window) === responder
    }

    @discardableResult
    package func restore(in window: NSWindow) -> Bool {
        guard let responder, responder.window === window, !responder.isHiddenOrHasHiddenAncestor,
              (responder as? NSControl)?.isEnabled != false else { return false }
        if Self.control(in: window) !== responder, !window.makeFirstResponder(responder) { return false }
        if let selection, let input = (responder as? NSControl)?.currentEditor() as? NSTextView {
            let length = input.string.utf16.count
            let location = min(selection.location, length)
            input.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
        return Self.control(in: window) === responder
    }
}
