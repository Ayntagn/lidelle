import Foundation
import LiteEditCore

@MainActor
final class InlinePredictionTabLookup {
    typealias Tab = LocalPrefixPredictor.UnloadedTab
    typealias Samples = [Tab: String]

    private var cached: Samples = [:]
    private var expires = ContinuousClock.now
    private var loading: [Tab] = []
    private var task: Task<Void, Never>?
    private var completion: ((Samples) -> Void)?
    private(set) var requestedOffset: Int?

    var samples: Samples {
        if ContinuousClock.now >= expires { cached.removeAll(keepingCapacity: true) }
        return cached
    }

    deinit { task?.cancel() }

    func discardDelivery() {
        requestedOffset = nil
        completion = nil
    }

    func load(_ tabs: [Tab], at offset: Int, completion: @escaping (Samples) -> Void) {
        requestedOffset = offset
        self.completion = completion
        guard tabs != loading else { return }
        task?.cancel()
        loading = tabs
        let worker = Task.detached(priority: .utility) {
            var results: Samples = [:]
            for tab in tabs where !Task.isCancelled {
                // Cache an empty sample too, so inaccessible files do not
                // schedule a read on each character typed.
                results[tab] = Self.readPrefix(of: tab.url)
            }
            return results
        }
        task = Task { [weak self] in
            let results = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.loading = []
            self.task = nil
            if self.cached.count + results.count > LocalPrefixPredictor.openTabSampleLimit {
                self.cached.removeAll(keepingCapacity: true)
            }
            self.cached.merge(results) { _, recent in recent }
            self.expires = .now + .seconds(15)
            let deliver = self.completion
            self.discardDelivery()
            deliver?(self.cached)
        }
    }

    private nonisolated static func readPrefix(of url: URL) -> String {
        let byteLimit = 16_384
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: byteLimit) else { return "" }
        let truncated = bytes.count == byteLimit
        let end = truncated ? (bytes.lastIndex(where: { $0 <= 32 || $0 == 59 }) ?? bytes.startIndex) : bytes.endIndex
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}
