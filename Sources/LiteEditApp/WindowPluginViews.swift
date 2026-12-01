import AppKit
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI

/// Tracks the owner of each view and keeps unmounted sidebar factories cold.
@MainActor
final class WindowPluginViews {
    private struct Key: Hashable {
        let slot: PluginSlot
        let instance: PluginInstance
    }

    private final class Registration {
        let factory: @MainActor () -> AnyObject?
        var controller: NSViewController?
        var unmount: (() -> Void)?

        init(factory: @escaping @MainActor () -> AnyObject?) { self.factory = factory }

        @MainActor
        func resolve() -> NSViewController? {
            if let controller { return controller }
            let object = factory()
            if let viewController = object as? NSViewController {
                controller = viewController
            } else if let view = object as? NSView {
                let wrapper = NSViewController()
                wrapper.view = view
                controller = wrapper
            }
            return controller
        }
    }

    private var registrations: [Key: Registration] = [:]

    func controller(in slot: PluginSlot, for layout: EditorPaneTree) -> NSViewController? {
        registrations.first { key, _ in
            guard key.slot == slot else { return false }
            switch key.instance.scope {
            case .window, .workspace: return true
            case let .pane(id): return id == layout.focusedPaneID
            case let .document(id): return id == layout.focusedDocumentID
            }
        }?.value.resolve()
    }

    func update(_ slot: PluginSlot, instance: PluginInstance,
                factory: (@MainActor () -> AnyObject?)?, in window: WindowCoordinator) {
        let key = Key(slot: slot, instance: instance)
        if let previous = registrations.removeValue(forKey: key) { previous.unmount?() }
        guard let factory else {
            if case let .sidebar(id) = slot, window.currentPanel.id == id { window.sidebarHost.clear() }
            if case .inspector = slot { window.inspectorVC?.setOutline(nil) }
            return
        }
        let registration = Registration(factory: factory)
        registrations[key] = registration
        switch slot {
        case .sidebar, .inspector, .reviewWindow:
            break
        case .editorPane, .paneAccessory:
            mountPaneView(slot, instance: instance, registration: registration, in: window)
        case .bottomDrawer:
            if let drawer = window.drawerVC { mountChild(registration, in: drawer) }
        case .overlay:
            mountChild(registration, in: window.workspaceVC)
        }
    }

    func mountDrawerViews(in drawer: BottomDrawerViewController) {
        for (key, registration) in registrations where registration.unmount == nil {
            guard case .bottomDrawer = key.slot else { continue }
            mountChild(registration, in: drawer)
        }
    }

    private func mountPaneView(_ slot: PluginSlot, instance: PluginInstance, registration: Registration,
                               in window: WindowCoordinator) {
        let pane: EditorPaneViewController?
        if case let .pane(id) = instance.scope { pane = window.panes[id] }
        else { pane = window.focusedPane }
        guard let pane, let controller = registration.resolve() else { return }
        if slot == .editorPane {
            pane.setMediaPreview(controller)
            registration.unmount = { [weak pane, weak controller] in
                if pane?.mediaPreview === controller { pane?.setMediaPreview(nil) }
            }
        } else {
            pane.setMarkdownPreview(controller)
            registration.unmount = { [weak pane, weak controller] in
                if let controller { pane?.removePaneAccessory(controller) }
            }
        }
    }

    private func mountChild(_ registration: Registration, in parent: NSViewController) {
        guard let controller = registration.resolve() else { return }
        parent.addChild(controller)
        let view = controller.view
        view.translatesAutoresizingMaskIntoConstraints = false
        parent.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: parent.view.topAnchor),
            view.bottomAnchor.constraint(equalTo: parent.view.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: parent.view.trailingAnchor),
        ])
        registration.unmount = { [weak controller] in
            controller?.view.removeFromSuperview()
            controller?.removeFromParent()
        }
    }
}
