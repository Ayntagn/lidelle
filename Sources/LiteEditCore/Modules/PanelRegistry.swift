import Foundation

package struct PanelID: Hashable, Sendable {
    package let rawValue: String

    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

package enum PanelPlacement {
    case sidebar, bottom, auxiliary
}

package struct PanelDescriptor {
    package let id: PanelID
    package let placement: PanelPlacement
    package let title: String
    package let icon: String?
    package let badge: String?
    package let makeView: @MainActor () -> AnyObject

    package init(id: PanelID, placement: PanelPlacement, title: String, icon: String? = nil,
                 badge: String? = nil, makeView: @escaping @MainActor () -> AnyObject) {
        self.id = id
        self.placement = placement
        self.title = title
        self.icon = icon
        self.badge = badge
        self.makeView = makeView
    }
}

@MainActor
package final class PanelRegistry {
    package private(set) var descriptors: [PanelDescriptor] = []

    package init() {}

    @discardableResult
    package func register(_ descriptor: PanelDescriptor) -> Bool {
        guard !descriptors.contains(where: { $0.id == descriptor.id }) else { return false }
        descriptors.append(descriptor)
        return true
    }

    package func unregister(_ id: PanelID) {
        descriptors.removeAll { $0.id == id }
    }
}
