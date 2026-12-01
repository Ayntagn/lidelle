import AppKit
import LiteEditCore
import LiteEditWorkspaceUI

@MainActor
enum WorkspaceNavigationCommand {
    case back, forward, previousTab, nextTab, selectTab(Int)

    static let all: [Self] = [.back, .forward, .previousTab, .nextTab] + (1...9).map(Self.selectTab)

    var modifiers: NSEvent.ModifierFlags {
        switch self {
        case .back: .control
        case .forward: [.control, .shift]
        case .previousTab, .nextTab: [.command, .shift]
        case .selectTab: .command
        }
    }

    var descriptor: CommandDescriptor {
        let id: CommandID
        let title: String
        let key: String
        switch self {
        case .back: (id, title, key) = (.goBack, "Go Back", "-")
        case .forward: (id, title, key) = (.goForward, "Go Forward", "-")
        case .previousTab: (id, title, key) = (CommandID("navigation.previousTab"), "Previous Tab", "[")
        case .nextTab: (id, title, key) = (CommandID("navigation.nextTab"), "Next Tab", "]")
        case let .selectTab(number):
            key = String(number)
            id = CommandID("navigation.selectTab." + key)
            title = "Select Tab " + key
        }
        return CommandDescriptor(id: id, title: title, shortcut: key, category: "View",
                                 shortcutDisplay: shortcutDisplay(key, modifiers: modifiers))
    }

    func isAvailable(in coordinator: WindowCoordinator) -> Bool {
        guard coordinator.window?.attachedSheet == nil else { return false }
        let panel = coordinator.commandReviewWindow
        let owner = panel ?? coordinator.window
        guard (owner?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if let panel, let allowed = coordinator.reviewWindow?.validate(descriptor.id, in: panel) { return allowed }
        switch self {
        case .back: return coordinator.navigationHistory.canGoBack
        case .forward: return coordinator.navigationHistory.canGoForward
        case .previousTab, .nextTab: return coordinator.tabBar.tabs.count > 1
        case let .selectTab(number): return coordinator.tabBar.tabs.indices.contains(number - 1)
        }
    }

    func perform(in coordinator: WindowCoordinator) {
        if let panel = coordinator.commandReviewWindow,
           coordinator.reviewWindow?.run(descriptor.id, in: panel) == true { return }
        switch self {
        case .back: coordinator.navigateHistory(back: true)
        case .forward: coordinator.navigateHistory(back: false)
        case .previousTab: coordinator.stepTab(by: -1)
        case .nextTab: coordinator.stepTab(by: 1)
        case let .selectTab(number): coordinator.selectTab(at: number - 1)
        }
    }
}

extension WindowCoordinator {
    func installWorkspaceNavigationCommands() {
        for command in WorkspaceNavigationCommand.all {
            var descriptor = command.descriptor
            descriptor.isEnabled = { [weak self] in self.map(command.isAvailable) ?? false }
            commands.register(descriptor, recordInHistory: false) { [weak self] in
                if let self { command.perform(in: self) }
            }
        }
    }

    func stepTab(by direction: Int) {
        let tabs = tabBar.tabs
        guard let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return }
        selectTab(at: (tabs.count + index + direction) % tabs.count)
    }

    func selectTab(at index: Int) {
        let tabs = tabBar.tabs
        guard tabs.indices.contains(index) else { return }
        selectTab(tabs[index].id, in: editorLayout.focusedPaneID)
    }

    func handleWorkspaceNavigationShortcut(_ event: NSEvent) -> Bool {
        guard window?.attachedSheet == nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers, modifiers) {
        case ("[", .command) where editorHasFocus: return commands.execute(.goBack)
        case ("]", .command) where editorHasFocus: return commands.execute(.goForward)
        case ("-", .control): return commands.execute(.goBack)
        case ("_", [.control, .shift]), ("-", [.control, .shift]): return commands.execute(.goForward)
        case ("{", [.command, .shift]): return commands.execute(WorkspaceNavigationCommand.previousTab.descriptor.id)
        case ("}", [.command, .shift]): return commands.execute(WorkspaceNavigationCommand.nextTab.descriptor.id)
        default: return false
        }
    }
}
