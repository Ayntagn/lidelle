import CoreServices
import Foundation

public final class GitWatcher: @unchecked Sendable {
    private let events: GitWatchEvents
    private var stream: FSEventStreamRef?

    public init(
        repository: GitRepository,
        debounceInterval: TimeInterval = 0.2,
        onChange: @escaping @Sendable () -> Void
    ) throws {
        let events = GitWatchEvents(debounceInterval: debounceInterval, onChange: onChange)
        self.events = events

        let paths = Self.watchedPaths(for: repository)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(events).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                guard let info else { return }
                Unmanaged<GitWatchEvents>.fromOpaque(info).takeUnretainedValue().schedule()
            },
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,
            flags
        ) else {
            throw GitError.watcherFailed
        }
        FSEventStreamSetDispatchQueue(stream, events.queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw GitError.watcherFailed
        }
        self.stream = stream
    }

    public func stop() {
        events.sync {
            guard let stream else { return }
            self.stream = nil
            events.stop()
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    deinit {
        stop()
    }

    private static func watchedPaths(for repository: GitRepository) -> [String] {
        let candidates = Set([repository.root, repository.gitDirectory, repository.commonDirectory]
            .map { $0.resolvingSymlinksInPath().path })
        return candidates.sorted().filter { path in
            !candidates.contains { parent in
                parent != path && path.hasPrefix(parent == "/" ? "/" : parent + "/")
            }
        }
    }
}

private final class GitWatchEvents: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.liteedit.git.watcher")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let debounceInterval: TimeInterval
    private let onChange: @Sendable () -> Void
    private var pending: DispatchWorkItem?
    private var stopped = false

    init(debounceInterval: TimeInterval, onChange: @escaping @Sendable () -> Void) {
        self.debounceInterval = max(0, debounceInterval)
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: true)
    }

    func schedule() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pending = nil
            self.onChange()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        stopped = true
        pending?.cancel()
        pending = nil
    }

    func sync(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            work()
        } else {
            queue.sync(execute: work)
        }
    }
}
