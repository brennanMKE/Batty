// HostSupervisorDependencies.swift

import Darwin
import Foundation
import HostProtocol
import PTYShim

/// A cancellable piece of deferred work.
public nonisolated final class HostScheduledWork: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let onCancel: (@Sendable () -> Void)?

    public init(onCancel: (@Sendable () -> Void)? = nil) {
        self.onCancel = onCancel
    }

    public var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    public func cancel() {
        let first = lock.withLock {
            defer { cancelled = true }
            return !cancelled
        }
        if first { onCancel?() }
    }
}

/// Where the helper's timers come from, so tests advance time explicitly.
public nonisolated protocol HostScheduling: Sendable {
    var now: Date { get }
    /// Time since some fixed moment, not counting time the Mac slept. Use
    /// it to decide that something took too long; `now` counts sleep and
    /// moves when the clock is set.
    var uptime: Duration { get }
    /// Runs `work` on `queue` after `seconds`, unless cancelled first.
    func schedule(after seconds: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> HostScheduledWork
}

public nonisolated struct DispatchHostScheduler: HostScheduling {
    public init() {}

    public var now: Date { Date() }

    public var uptime: Duration { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) }

    public func schedule(after seconds: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> HostScheduledWork {
        let handle = HostScheduledWork()
        queue.asyncAfter(deadline: .now() + seconds) {
            guard !handle.isCancelled else { return }
            work()
        }
        return handle
    }
}

/// Reaps a child and reports its exit status as a shell would: the exit code,
/// or 128 plus the signal.
public nonisolated protocol ChildWatching: Sendable {
    func watch(pid: pid_t, queue: DispatchQueue, onExit: @escaping @Sendable (Int32) -> Void) -> HostScheduledWork
}

/// A ``ChildReaper`` behind ``ChildWatching``.
public nonisolated struct ProcessChildWatcher: ChildWatching {
    private let waiter: any ChildWaiting
    private let exitObserver: any ProcessExitObserving
    private let blockingQueue: DispatchQueue

    public init(
        waiter: any ChildWaiting = SystemChildWaiter(),
        exitObserver: any ProcessExitObserving = DispatchProcessExitObserver(),
        blockingQueue: DispatchQueue = .global(qos: .utility)
    ) {
        self.waiter = waiter
        self.exitObserver = exitObserver
        self.blockingQueue = blockingQueue
    }

    public func watch(pid: pid_t, queue: DispatchQueue, onExit: @escaping @Sendable (Int32) -> Void) -> HostScheduledWork {
        let reaper = ChildReaper.watch(pid: pid, queue: queue, waiter: waiter, exitObserver: exitObserver, blockingQueue: blockingQueue) { outcome in
            onExit(outcome.exitCode)
        }
        return HostScheduledWork { reaper.cancel() }
    }
}

/// What the supervisor needs from the outside world, injected so tests run
/// with fake PTYs, fake signals and a manual clock.
public nonisolated struct HostSupervisorDependencies: Sendable {
    public var spawner: any PTYSpawner
    public var scheduler: any HostScheduling
    public var childWatcher: any ChildWatching
    /// `killpg`, returning 0 or errno. Signal 0 probes whether the group
    /// still has members.
    public var signalGroup: @Sendable (_ pgid: pid_t, _ signal: Int32) -> Int32
    /// `TIOCSWINSZ` on a master, returning 0 or errno.
    public var setSize: @Sendable (_ fd: Int32, _ cols: UInt16, _ rows: UInt16, _ xpixel: UInt16, _ ypixel: UInt16) -> Int32
    /// Called once on the supervisor's queue when it is done for good.
    public var exitProcess: @Sendable () -> Void
    /// `tcgetpgrp` on a master: the terminal's foreground process group, or
    /// -1.
    public var foregroundGroup: @Sendable (_ fd: Int32) -> pid_t
    /// `TIOCGWINSZ` on a master, or nil when it has no size.
    public var getSize: @Sendable (_ fd: Int32) -> (cols: UInt16, rows: UInt16)?

    public init(
        spawner: any PTYSpawner,
        scheduler: any HostScheduling,
        childWatcher: any ChildWatching,
        signalGroup: @escaping @Sendable (pid_t, Int32) -> Int32,
        setSize: @escaping @Sendable (Int32, UInt16, UInt16, UInt16, UInt16) -> Int32,
        exitProcess: @escaping @Sendable () -> Void,
        foregroundGroup: @escaping @Sendable (Int32) -> pid_t = { _ in -1 },
        getSize: @escaping @Sendable (Int32) -> (cols: UInt16, rows: UInt16)? = { _ in nil }
    ) {
        self.spawner = spawner
        self.scheduler = scheduler
        self.childWatcher = childWatcher
        self.signalGroup = signalGroup
        self.setSize = setSize
        self.exitProcess = exitProcess
        self.foregroundGroup = foregroundGroup
        self.getSize = getSize
    }

    public static func live(exitProcess: @escaping @Sendable () -> Void) -> HostSupervisorDependencies {
        HostSupervisorDependencies(
            spawner: ShimPTYSpawner(),
            scheduler: DispatchHostScheduler(),
            childWatcher: ProcessChildWatcher(),
            signalGroup: { pgid, signal in
                // Never our own group, never init's or a broadcast.
                guard pgid > 1, pgid != getpgrp() else { return EINVAL }
                return killpg(pgid, signal) == 0 ? 0 : errno
            },
            setSize: { fd, cols, rows, xpixel, ypixel in batty_pty_set_size(fd, cols, rows, xpixel, ypixel) },
            exitProcess: exitProcess,
            foregroundGroup: { fd in tcgetpgrp(fd) },
            getSize: liveSize
        )
    }

    @Sendable public static func liveSize(_ fd: Int32) -> (cols: UInt16, rows: UInt16)? {
        var size = winsize()
        guard ioctl(fd, TIOCGWINSZ, &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return nil }
        return (size.ws_col, size.ws_row)
    }
}
