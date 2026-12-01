import AppKit

@MainActor
package final class FloatingPickerCoordinator {
    package typealias Intent = UInt64

    private var generation: Intent = 0
    private weak var intendedWindow: NSWindow?
    private weak var intentFocusWindow: NSWindow?
    private weak var active: QuickOpenPanel?
    private var intentFocus: FieldEditorFocus?
    private var sourceFocus: FieldEditorFocus?
    private let restoreFallback: () -> Void

    package init(restoreFallback: @escaping () -> Void = {}) {
        self.restoreFallback = restoreFallback
    }

    package func begin(in window: NSWindow) -> Intent? {
        guard canShow(in: window) else { return nil }
        let owner = focusWindow(in: window)
        generation += 1
        intendedWindow = window
        intentFocusWindow = owner
        intentFocus = FieldEditorFocus.capture(in: owner)
        sourceFocus = owner === window ? intentFocus : active?.sourceFocus
        return generation
    }

    package func isCurrent(_ intent: Intent, in window: NSWindow) -> Bool {
        let owner = focusWindow(in: window)
        guard intent == generation, intendedWindow === window, intentFocusWindow === owner,
              canShow(in: window) else { return false }
        return intentFocus?.ownsCurrentFocus(in: owner) ?? (FieldEditorFocus.control(in: owner) == nil)
    }

    @discardableResult
    package func present(_ panel: QuickOpenPanel, in window: NSWindow, intent: Intent) -> Bool {
        guard isCurrent(intent, in: window) else { return false }
        let focus = sourceFocus
        clearIntent()
        let previous = active
        active = nil
        previous?.dismiss(.superseded)
        guard generation == intent, canShow(in: window) else { return false }
        active = panel
        panel.pickerCoordinator = self
        panel.present(in: window, restoring: focus)
        return true
    }

    package func dismiss(_ outcome: QuickOpenPanel.Dismissal = .cancelled) {
        invalidateIntent()
        let panel = active
        active = nil
        panel?.dismiss(outcome)
    }

    package func dismissDocumentSymbolPicker() -> Bool {
        guard active?.presentsDocumentSymbols == true, active?.isVisible == true else { return false }
        dismiss()
        return true
    }

    func didDismiss(_ panel: QuickOpenPanel) {
        guard panel === active else { return }
        active = nil
        invalidateIntent()
    }

    private func invalidateIntent() {
        clearIntent()
        generation += 1
    }

    private func clearIntent() {
        intendedWindow = nil
        intentFocusWindow = nil
        intentFocus = nil
        sourceFocus = nil
    }

    func restoreSource(_ focus: FieldEditorFocus?, in window: NSWindow) {
        if focus?.restore(in: window) != true { restoreFallback() }
    }

    private func canShow(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        if window.isVisible, let key = NSApp.keyWindow, key !== window, key.parent !== window { return false }
        return (focusWindow(in: window).firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    private func focusWindow(in window: NSWindow) -> NSWindow {
        if let active, active.isKeyWindow { return active }
        return window
    }
}
