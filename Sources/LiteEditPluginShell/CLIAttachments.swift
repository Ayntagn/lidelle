import LiteEditPluginAPI
import LiteEditCLIProtocol
import Foundation
import LiteEditCore

/// Tracks the IDs of the attachments originally opened by each invocation.
/// A copy is independent, while a deduplicating move explicitly transfers the ID.
@MainActor
package final class CLIAttachments {
    private struct Invocation {
        var tabs: Set<EditorTabID>
        var input: DocumentID?
        let wait: Bool
        let reply: (CLIFrame.Kind, String?) -> Void
    }

    private var invocations: [UUID: Invocation] = [:]

    package func attach(_ id: UUID, tabs: Set<EditorTabID>, input: DocumentID?, wait: Bool = true,
                reply: @escaping (CLIFrame.Kind, String?) -> Void = { _, _ in }) {
        invocations[id] = Invocation(tabs: tabs, input: input, wait: wait, reply: reply)
    }

    package func tabs(for id: UUID) -> Set<EditorTabID> { invocations[id]?.tabs ?? [] }

    package func transfer(from original: EditorTabID, to survivor: EditorTabID) {
        guard original != survivor else { return }
        for id in Array(invocations.keys) {
            if invocations[id]?.tabs.remove(original) != nil { invocations[id]?.tabs.insert(survivor) }
        }
    }

    package func reconcile(_ tree: EditorPaneTree, stopInput: (DocumentID) -> Void) {
        guard !invocations.isEmpty else { return }
        let live = Set(tree.allPanes.flatMap { $0.tabs.map(\.id) })
        for id in Array(invocations.keys) {
            guard let invocation = invocations[id] else { continue }
            let remaining = invocation.tabs.intersection(live)
            if !remaining.isEmpty {
                invocations[id]?.tabs = remaining
            } else if let input = invocation.input {
                finish(id, kind: .failure, message: L10n.text("The standard input tab was closed."))
                stopInput(input)
            } else {
                finish(id)
            }
        }
    }

    package func inputEnded(_ id: UUID) {
        guard let invocation = invocations[id] else { return }
        invocations[id]?.input = nil
        if !invocation.wait { finish(id) }
    }

    package func detach(_ id: UUID) { invocations[id] = nil }

    func closeAll(inputFailure: String, stopInput: (DocumentID) -> Void) {
        for id in Array(invocations.keys) {
            if let input = invocations[id]?.input {
                finish(id, kind: .failure, message: inputFailure)
                stopInput(input)
            } else {
                finish(id)
            }
        }
    }

    private func finish(_ id: UUID, kind: CLIFrame.Kind = .finished, message: String? = nil) {
        invocations.removeValue(forKey: id)?.reply(kind, message)
    }
}

@MainActor
package final class CLIHandoff {
    private var pending: Set<UUID> = []
    private var completed: [UUID] = []

    func accept(_ marker: URL, in shell: WorkspaceShellPlugin) {
        guard let rendezvous = try? CLIRendezvous.verify(marker: marker),
              !completed.contains(rendezvous.id), pending.insert(rendezvous.id).inserted else { return }
        Task.detached(priority: .userInitiated) { [weak shell] in
            let id = rendezvous.id
            if let shell, let socket = try? rendezvous.connect() {
                await Self.serve(socket, id: id, in: shell)
            }
            await self.didFinish(id)
        }
    }

    package nonisolated static func serve(_ socket: CLISocket, id: UUID, in shell: WorkspaceShellPlugin) async {
        guard await shell.track(socket, id: id) else {
            socket.interrupt()
            return
        }
        var input: DocumentID?
        var accepted = false
        do {
            try socket.send(.init(kind: .hello, id: id))
            let frame = try await socket.receiveAsync(for: id)
            guard frame.kind == .request, let request = frame.request, request.isValid else {
                throw CLIError(L10n.text("Invalid LiteEdit CLI request."))
            }
            try socket.setTimeout(seconds: 0)
            let opened = try await shell.beginCLIHandoff(request, id: id, socket: socket)
            accepted = true
            input = opened.input
            if let document = input {
                try await receiveInput(socket, id: id, update: { text in
                    await shell.updateCLIInput(document, text: text)
                }, finish: { truncated in
                    await shell.endCLIHandoffInput(document, invocation: id, truncated: truncated)
                })
                input = nil
            }
            if request.wait {
                // An otherwise idle client keeps its write end open. An
                // asynchronous read detects interruption without occupying a
                // cooperative executor thread.
                _ = try? await socket.receiveAsync(for: id)
            }
        } catch {
            if !accepted { try? socket.send(.init(kind: .failure, id: id, message: error.localizedDescription)) }
            if let input { await shell.finishCLIInput(input, truncated: true) }
        }
        socket.interrupt()
        await shell.detachCLIInvocation(id)
    }

    private func didFinish(_ id: UUID) {
        pending.remove(id)
        completed.append(id)
        if completed.count > 128 { completed.removeFirst() }
    }

    private nonisolated static func receiveInput(
        _ socket: CLISocket, id: UUID,
        update: (String) async -> Void, finish: (Bool) async -> Void
    ) async throws {
        var decoder = CLIUTF8Stream()
        var text = ""
        var bytesReceived = 0
        var lastUpdate = ContinuousClock.now
        var hasPendingText = false
        while true {
            if hasPendingText {
                let elapsed = ContinuousClock.now - lastUpdate
                let timeout = Int32(max(0, 200 - elapsed.components.seconds * 1000
                                        - elapsed.components.attoseconds / 1_000_000_000_000_000))
                let ready = timeout > 0 ? try await socket.waitForInput(milliseconds: timeout) : false
                if !ready {
                    await update(text)
                    hasPendingText = false
                    lastUpdate = .now
                }
            }
            let frame = try await socket.receiveAsync(for: id)
            switch frame.kind {
            case .chunk:
                guard let bytes = frame.bytes, (1...CLIFrame.chunkBytes).contains(bytes.count),
                      bytes.count <= CLIFrame.stdinLimit - bytesReceived else {
                    throw CLIError(L10n.text("Invalid standard input chunk."))
                }
                bytesReceived += bytes.count
                let fragment = decoder.decode(bytes)
                if !fragment.isEmpty {
                    text.append(fragment)
                    hasPendingText = true
                }
            case .eof:
                let truncated = frame.truncated == true
                if !truncated { text.append(decoder.decode(Data(), finished: true)) }
                await update(text)
                await finish(truncated)
                return
            default:
                throw CLIError(L10n.text("Unexpected standard input message."))
            }
        }
    }
}
