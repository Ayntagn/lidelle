import CoreServices
import Darwin
import Foundation
import LiteEditCore

/// Bridges the native file-event stream to the workspace's path batches.
package final class WorkspaceWatcher {
    private let events: WorkspaceWatchEvents
    private let stream: FSEventStreamRef

    package init?(root: URL, onChanges: @escaping @MainActor @Sendable (WorkspacePathChanges) -> Void) {
        let events = WorkspaceWatchEvents(root: root, onChanges: onChanges)
        self.events = events

        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(events).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(nil, { _, context, count, paths, flags, _ in
            guard let context else { return }
            let events = Unmanaged<WorkspaceWatchEvents>.fromOpaque(context).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0..<count {
                events.record(path: String(cString: names[index]), flags: flags[index])
            }
            events.scheduleDelivery()
        }, &context, [events.watchedPath] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, flags) else {
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, events.queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        events.sync {
            events.stop()
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

/// Stream callbacks and mutable batch state are confined to `queue`.
package final class WorkspaceWatchEvents: @unchecked Sendable {
    package let queue = DispatchQueue(label: "com.liteedit.workspace.watcher")
    package let watchedPath: String
    private let queueKey = DispatchSpecificKey<Bool>()
    private let root: URL
    private let pathAliases: [String]
    private let onChanges: @MainActor @Sendable (WorkspacePathChanges) -> Void
    private var entries: Set<URL> = []
    private var documents: Set<URL> = []
    private var requiresRescan = false
    private var pending: DispatchWorkItem?
    private var stopped = false

    package init(root: URL, onChanges: @escaping @MainActor @Sendable (WorkspacePathChanges) -> Void) {
        self.root = root.standardizedFileURL
        let resolvedPath = root.resolvingSymlinksInPath().path
        // Foundation can strip /private from existing paths. Resolve the root
        // once so removed and renamed leaves still match both spellings.
        if let canonicalPath = realpath(root.path, nil) {
            watchedPath = String(cString: canonicalPath)
            free(canonicalPath)
        } else {
            watchedPath = resolvedPath
        }
        pathAliases = [watchedPath, self.root.path, resolvedPath]
        self.onChanges = onChanges
        queue.setSpecific(key: queueKey, value: true)
    }

    package func record(path rawPath: String, flags: FSEventStreamEventFlags) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped, !requiresRescan else { return }
        let scanFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged |
                                                 kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
        guard let url = workspaceURL(for: rawPath) else {
            if flags & scanFlags != 0 { requiresRescan = true }
            return
        }
        guard WorkspacePathChanges.accepts(url, in: root) else { return }
        let structural = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                                                  kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemInodeMetaMod)
        let content = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemChangeOwner |
                                              kFSEventStreamEventFlagItemXattrMod)
        // A directory notification can be the only event for changes below it.
        if flags & scanFlags != 0 || documents.count >= 512 || url.path == root.path || flags & (structural | content) == 0 {
            requiresRescan = true
            return
        }
        if flags & structural != 0 { entries.insert(url) }
        documents.insert(url)
    }

    private func workspaceURL(for path: String) -> URL? {
        for alias in pathAliases {
            if path == alias { return root }
            let prefix = alias == "/" ? "/" : alias + "/"
            if path.hasPrefix(prefix) {
                return root.appendingPathComponent(String(path.dropFirst(prefix.count)))
            }
        }
        return nil
    }

    package func scheduleDelivery() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped, pending == nil, requiresRescan || !documents.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pending = nil
            let changes = WorkspacePathChanges(root: self.root, entries: self.entries, documents: self.documents,
                                               requiresRescan: self.requiresRescan)
            self.entries.removeAll(keepingCapacity: true)
            self.documents.removeAll(keepingCapacity: true)
            self.requiresRescan = false
            Task { @MainActor [weak self] in
                guard let self, self.sync({ !self.stopped }) else { return }
                self.onChanges(changes)
            }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }

    package func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        stopped = true
        pending?.cancel()
        pending = nil
    }

    package func sync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            return work()
        }
        return queue.sync(execute: work)
    }
}
