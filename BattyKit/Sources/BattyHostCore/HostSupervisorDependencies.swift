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
    /// Runs `work` on `queue` after `seconds`, unless cancelled first.
    func schedule(after seconds: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> HostScheduledWork
}

public nonisolated struct DispatchHostScheduler: HostScheduling {
    public init() {}

    public var now: Date { Date() }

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

/// A process-exit dispatch source, then `waitpid`.
public nonisolated struct ProcessChildWatcher: ChildWatching {
    public init() {}

    public func watch(pid: pid_t, queue: DispatchQueue, onExit: @escaping @Sendable (Int32) -> Void) -> HostScheduledWork {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        let reaped = HostScheduledWork()
        let check: @Sendable () -> Void = {
            guard !reaped.isCancelled else { return }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            guard result == pid || (result < 0 && errno == ECHILD) else { return }
            reaped.cancel()
            source.cancel()
            onExit(result == pid ? batty_wait_status_exit_code(status) : 255)
        }
        source.setEventHandler(handler: check)
        source.resume()
        // A child that exited before the source existed raises no event.
        queue.async(execute: check)
        return HostScheduledWork {
            source.cancel()
        }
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

    public init(
        spawner: any PTYSpawner,
        scheduler: any HostScheduling,
        childWatcher: any ChildWatching,
        signalGroup: @escaping @Sendable (pid_t, Int32) -> Int32,
        setSize: @escaping @Sendable (Int32, UInt16, UInt16, UInt16, UInt16) -> Int32,
        exitProcess: @escaping @Sendable () -> Void,
        foregroundGroup: @escaping @Sendable (Int32) -> pid_t = { _ in -1 }
    ) {
        self.spawner = spawner
        self.scheduler = scheduler
        self.childWatcher = childWatcher
        self.signalGroup = signalGroup
        self.setSize = setSize
        self.exitProcess = exitProcess
        self.foregroundGroup = foregroundGroup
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
            foregroundGroup: { fd in tcgetpgrp(fd) }
        )
    }
}
