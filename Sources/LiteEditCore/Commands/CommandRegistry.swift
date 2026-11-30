import Foundation

package struct CommandID: Hashable, Sendable {
    package let rawValue: String

    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

package struct CommandDescriptor: Sendable {
    package let id: CommandID
    package let title: String
    package let shortcut: String?

    package init(id: CommandID, title: String, shortcut: String? = nil) {
        self.id = id
        self.title = title
        self.shortcut = shortcut
    }
}

@MainActor
package final class CommandRegistry {
    private var entries: [CommandID: (CommandDescriptor, () -> Void)] = [:]

    package init() {}

    @discardableResult
    package func register(_ descriptor: CommandDescriptor, action: @escaping () -> Void) -> Bool {
        guard entries[descriptor.id] == nil else { return false }
        entries[descriptor.id] = (descriptor, action)
        return true
    }

    package func unregister(_ id: CommandID) {
        entries[id] = nil
    }

    package func descriptor(for id: CommandID) -> CommandDescriptor? {
        entries[id]?.0
    }

    @discardableResult
    package func execute(_ id: CommandID) -> Bool {
        guard let action = entries[id]?.1 else { return false }
        action()
        return true
    }
}
