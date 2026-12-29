// DirectoryChangeWatcher.swift

import BattyXPCCore
import CoreServices
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "DirectoryChangeWatcher")

public nonisolated protocol DirectoryChangeWatching: AnyObject, Sendable {
    func start(onChange: @escaping @Sendable ([String]) -> Void)
    func stop()
}

public nonisolated enum StaticChangeFilter {
    /// A change counts when it is under the root and no path component below
    /// the root starts with a dot (`.git/`, editor swap files).
    public static func isRelevant(path: String, root: String) -> Bool {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        guard trimmed == root || trimmed.hasPrefix(root + "/") else { return false }
        return !trimmed.dropFirst(root.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// Paths to report for one FSEvents callback. A `MustScanSubDirs`
    /// event, coalesced or dropped, may carry an ancestor of the root
    /// (`FSEvents.h`), so it reports the root itself. A `HistoryDone`
    /// sentinel's path is meaningless (`FSEvents.h`), so it is skipped.
    public static func relevantPaths(_ paths: [String], flags: [FSEventStreamEventFlags], root: String) -> [String] {
        let rescan = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped)
        var result: [String] = []
        for (index, path) in paths.enumerated() {
            let flag = index < flags.count ? flags[index] : 0
            if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 { continue }
            let candidate: String?
            if isRelevant(path: path, root: root) {
                candidate = path
            } else if flag & rescan != 0 && !isUnder(path: path, root: root) {
                candidate = root
            } else {
                candidate = nil
            }
            if let candidate, !result.contains(candidate) { result.append(candidate) }
        }
        return result
    }

    private static func isUnder(path: String, root: String) -> Bool {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed == root || trimmed.hasPrefix(root + "/")
    }
}

/// FSEvents on one root, delivered on the watcher's own queue (never the
/// main queue). `root` should be a `realpath`, since FSEvents reports real
/// paths.
public nonisolated final class FSEventsDirectoryWatcher: DirectoryChangeWatching, @unchecked Sendable {
    private let root: String
    private let queue = DispatchQueue(label: "co.sstools.Batty.DirectoryChangeWatcher")
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var onChange: (@Sendable ([String]) -> Void)?

    public init(root: String) {
        self.root = root
    }

    /// False after `start` when FSEvents refused the stream.
    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stream != nil
    }

    public func start(onChange: @escaping @Sendable ([String]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard stream == nil else { return }
        self.onChange = onChange
        // A concrete start ID instead of `SinceNow`: every change made after
        // `start` returns has a larger ID, so fseventsd reports it as history
        // (then `HistoryDone`) or live, even if it handles the change before
        // the stream is registered.
        let since = FSEventsGetCurrentEventId()
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, paths, eventFlags, _ in
                guard let info else { return }
                let watcher = Unmanaged<FSEventsDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
                let array = unsafeBitCast(paths, to: NSArray.self)
                let list = (0..<count).compactMap { array[$0] as? String }
                let flagList = (0..<count).map { eventFlags[$0] }
                watcher.deliver(list, flags: flagList)
            },
            &context,
            [root] as CFArray,
            since,
            0.05,
            flags
        ) else {
            logger.error("FSEventStreamCreate failed")
            self.onChange = nil
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            logger.error("FSEventStreamStart failed for the static server root")
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            self.onChange = nil
            return
        }
        stream = created
    }

    public func stop() {
        lock.lock()
        let current = stream
        stream = nil
        onChange = nil
        lock.unlock()
        guard let current else { return }
        FSEventStreamStop(current)
        FSEventStreamInvalidate(current)
        FSEventStreamRelease(current)
    }

    private func deliver(_ paths: [String], flags: [FSEventStreamEventFlags]) {
        lock.lock()
        let handler = onChange
        lock.unlock()
        let relevant = StaticChangeFilter.relevantPaths(paths, flags: flags, root: root)
        if !relevant.isEmpty { handler?(relevant) }
    }

    deinit {
        stop()
    }
}
