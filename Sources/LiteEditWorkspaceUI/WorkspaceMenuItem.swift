import AppKit

package final class WorkspaceMenuItem: NSMenuItem {
    private let perform: () -> Void

    package init(title: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    package required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() { perform() }
}
