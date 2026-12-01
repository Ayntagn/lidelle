import Foundation

package enum EditorEvent: Equatable, Sendable {
    case workspaceOpened(URL)
    case documentOpened(DocumentID)
    case paneLayoutChanged
    case paneFocusChanged(paneID: PaneID, documentID: DocumentID?)
    case activeDocumentChanged(DocumentID?)
    case documentEditabilityChanged(DocumentID)
    case documentContentChanged(id: DocumentID, revision: Int)
    case documentLanguageChanged(DocumentID)
    case documentFileURLChanged(DocumentID)
    case documentDiskStateChanged(DocumentID)
    case documentSaved(id: DocumentID, url: URL, languageChanged: Bool)
    case documentClosed(DocumentID)
    case repositoryCheckout
    case repositoryCommitted
    case repositoryWorktreeChanged
    case moduleActivated(String)
    case moduleDeactivated(String)
    case pluginStateChanged(String)
    case moduleSettingsChanged(ModuleSettingsStore.Change)
}

@MainActor
package final class EventBus {
    package struct Token: Hashable, Sendable {
        fileprivate let value = UUID()
    }

    private var subscriptions: [(token: Token, handler: (EditorEvent) -> Void)] = []
    private var pending: [EditorEvent] = []
    private var isDelivering = false
    private var deferred = 0

    package init() {}

    @discardableResult
    package func subscribe(_ handler: @escaping (EditorEvent) -> Void) -> Token {
        let token = Token()
        subscriptions.append((token, handler))
        return token
    }

    package func unsubscribe(_ token: Token) {
        subscriptions.removeAll { $0.token == token }
    }

    package func emit(_ event: EditorEvent) {
        emit([event])
    }

    // Queue nested emissions behind the current operation for every subscriber.
    func emit(_ events: [EditorEvent]) {
        pending.append(contentsOf: events)
        deliverPending()
    }

    func withDeferredDelivery<T>(_ operation: () throws -> T) rethrows -> T {
        deferred += 1
        defer {
            deferred -= 1
            deliverPending()
        }
        return try operation()
    }

    private func deliverPending() {
        guard deferred == 0, !isDelivering, !pending.isEmpty else { return }
        isDelivering = true
        var index = 0
        while index < pending.count {
            let event = pending[index]
            index += 1
            for subscription in subscriptions {
                subscription.handler(event)
            }
        }
        pending.removeAll(keepingCapacity: true)
        isDelivering = false
    }
}
