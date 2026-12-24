// GitRepositoryWatcher.swift

import CoreServices
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GitRepositoryWatcher")

/// Watches what a `GitWatchPlan` names with up to two FSEvents streams: the
/// working tree by folder, which stays cheap during a build, and the git
/// folders by file. Events are filtered on the watcher's own queue; only what
/// calls for a scan reaches the main queue.
public nonisolated final class GitRepositoryWatcher: GitStatusWatching, @unchecked Sendable {
    private let plan: GitWatchPlan
    private let since: FSEventStreamEventId
    private let queue = DispatchQueue(label: "co.sstools.Batty.GitRepositoryWatcher", qos: .utility)
    private let relay: Relay
    private let lock = NSLock()
    private var streams: [FSEventStreamRef] = []

    /// `since` is an event number from before the scan that made the plan, so
    /// a change between that scan and `start` is still reported.
    public init(plan: GitWatchPlan, since: FSEventStreamEventId, onEvent: @escaping @MainActor (GitWatchEvent) -> Void) {
        self.plan = plan
        self.since = since
        relay = Relay(filter: GitWatchFilter(plan: plan), onEvent: onEvent)
    }

    public func update(filter: GitWatchFilter) {
        relay.update(filter: filter)
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard streams.isEmpty else { return }
        // One stream has one level of detail, so the two levels need two.
        let files = makeStream(.files, roots: [plan.filesRoot], exclusions: plan.filesExclusions, flags: 0)
        let git = plan.gitRoots.isEmpty ? nil : makeStream(
            .git, roots: plan.gitRoots, exclusions: plan.gitExclusions, flags: kFSEventStreamCreateFlagFileEvents)
        streams = [files, git].compactMap { $0 }
        logger.info("started \(self.streams.count, privacy: .public) streams")
    }

    public func stop() {
        lock.lock()
        let current = streams
        streams = []
        lock.unlock()
        relay.end()
        for stream in current {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    deinit {
        stop()
    }

    /// Test-only: how many streams run.
    var streamCountForTesting: Int {
        lock.withLock { streams.count }
    }

    /// Test-only: returns once every change so far has reached the filter.
    func flushForTesting() {
        let current = lock.withLock { streams }
        for stream in current { FSEventStreamFlushSync(stream) }
    }

    private func makeStream(_ stream: GitWatchStream, roots: [String], exclusions: [String], flags: Int) -> FSEventStreamRef? {
        // The stream owns its sink: a callback may still run on `queue` while
        // `stop` returns, after the watcher is gone.
        let sink = Sink(stream: stream, relay: relay)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(sink).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Sink>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Sink>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let allFlags = FSEventStreamCreateFlags(
            flags | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, paths, eventFlags, _ in
                guard let info else { return }
                let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
                let array = unsafeBitCast(paths, to: NSArray.self)
                sink.receive((0..<count).compactMap { index in
                    (array[index] as? String).map { ($0, eventFlags[index]) }
                })
            },
            &context, roots as CFArray, since, 0.15, allFlags
        ) else {
            logger.error("FSEventStreamCreate failed")
            return nil
        }
        if !exclusions.isEmpty, !FSEventStreamSetExclusionPaths(created, exclusions as CFArray) {
            logger.error("FSEventStreamSetExclusionPaths failed")
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            logger.error("FSEventStreamStart failed")
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return nil
        }
        return created
    }

    private final class Sink: Sendable {
        let stream: GitWatchStream
        let relay: Relay

        init(stream: GitWatchStream, relay: Relay) {
            self.stream = stream
            self.relay = relay
        }

        func receive(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
            relay.receive(events, in: stream)
        }
    }

    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var filter: GitWatchFilter
        private var onEvent: (@MainActor (GitWatchEvent) -> Void)?

        init(filter: GitWatchFilter, onEvent: @escaping @MainActor (GitWatchEvent) -> Void) {
            self.filter = filter
            self.onEvent = onEvent
        }

        func update(filter: GitWatchFilter) {
            lock.withLock { self.filter = filter }
        }

        func end() {
            lock.withLock { onEvent = nil }
        }

        /// One stream only ever reports one kind of event, so a batch needs
        /// at most one call.
        func receive(_ events: [(path: String, flags: FSEventStreamEventFlags)], in stream: GitWatchStream) {
            let filter = lock.withLock { self.filter }
            guard let event = events.lazy.compactMap({ filter.event(path: $0.path, flags: $0.flags, in: stream) }).first else { return }
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    let onEvent = lock.withLock { self.onEvent }
                    onEvent?(event)
                }
            }
        }
    }
}
