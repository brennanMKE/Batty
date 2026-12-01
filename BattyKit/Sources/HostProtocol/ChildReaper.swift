// ChildReaper.swift

import BattyXPCCore
import Darwin
import Foundation
import OSLog
import PTYShim

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ChildReaper")

public nonisolated enum ChildWaitResult: Equatable, Sendable {
    case exited(rawStatus: Int32)
    case running
    case gone(errno: Int32)
}

/// `waitpid` on one child, injected so tests can script the "exit notified
/// before the child is reapable" window.
public nonisolated protocol ChildWaiting: Sendable {
    func wait(pid: pid_t, blocking: Bool) -> ChildWaitResult
}

public nonisolated struct SystemChildWaiter: ChildWaiting {
    public init() {}

    public func wait(pid: pid_t, blocking: Bool) -> ChildWaitResult {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, blocking ? 0 : WNOHANG)
            if result == pid { return .exited(rawStatus: status) }
            if result == 0 { return .running }
            if errno == EINTR { continue }
            return .gone(errno: errno)
        }
    }
}

/// Calls `handler` on `queue` when `pid` exits. The returned closure stops
/// observing.
public nonisolated protocol ProcessExitObserving: Sendable {
    func observeExit(of pid: pid_t, on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void
}

public nonisolated struct DispatchProcessExitObserver: ProcessExitObserving {
    public init() {}

    public func observeExit(of pid: pid_t, on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler(handler: handler)
        source.resume()
        return { source.cancel() }
    }
}

public nonisolated struct ReapOutcome: Equatable, Sendable {
    /// The exit code as a shell reports it (128 plus the signal), or 255
    /// when the child was already gone.
    public let exitCode: Int32
    /// False when `waitpid` failed (`ECHILD`: someone else reaped it).
    public let reaped: Bool

    public init(exitCode: Int32, reaped: Bool) {
        self.exitCode = exitCode
        self.reaped = reaped
    }
}

/// Reaps one child and reports it once. The kernel raises `NOTE_EXIT` before
/// the child becomes a zombie, so a `WNOHANG` wait right after the exit
/// event can still return 0; the reaper then finishes with a blocking wait on
/// `blockingQueue` and hops back to `queue`. All state is confined to `queue`.
public nonisolated final class ChildReaper: @unchecked Sendable {
    private let pid: pid_t
    private let queue: DispatchQueue
    private let waiter: any ChildWaiting
    private let blockingQueue: DispatchQueue
    private let onReaped: @Sendable (ReapOutcome) -> Void
    private var stopObserving: (@Sendable () -> Void)?
    private var finished = false
    private var cancelled = false
    private var blockingWaitStarted = false

    private init(pid: pid_t, queue: DispatchQueue, waiter: any ChildWaiting, blockingQueue: DispatchQueue, onReaped: @escaping @Sendable (ReapOutcome) -> Void) {
        self.pid = pid
        self.queue = queue
        self.waiter = waiter
        self.blockingQueue = blockingQueue
        self.onReaped = onReaped
    }

    /// Starts watching `pid`. `onReaped` runs once on `queue`, unless
    /// `cancel()` runs first.
    public static func watch(
        pid: pid_t,
        queue: DispatchQueue,
        waiter: any ChildWaiting = SystemChildWaiter(),
        exitObserver: any ProcessExitObserving = DispatchProcessExitObserver(),
        blockingQueue: DispatchQueue = .global(qos: .utility),
        onReaped: @escaping @Sendable (ReapOutcome) -> Void
    ) -> ChildReaper {
        let reaper = ChildReaper(pid: pid, queue: queue, waiter: waiter, blockingQueue: blockingQueue, onReaped: onReaped)
        let stop = exitObserver.observeExit(of: pid, on: queue) { [reaper] in reaper.exitNotified() }
        queue.async {
            reaper.stopObserving = stop
            if reaper.finished || reaper.cancelled {
                stop()
                return
            }
            // A child that exited before the observer existed may raise no event.
            reaper.check(afterExitEvent: false)
        }
        return reaper
    }

    /// Stops reporting. A blocking wait already in flight still reaps the
    /// child, so it never stays a zombie.
    public func cancel() {
        queue.async { [self] in
            guard !finished, !cancelled else { return }
            cancelled = true
            stopObserving?()
            stopObserving = nil
        }
    }

    private func exitNotified() {
        check(afterExitEvent: true)
    }

    private func check(afterExitEvent: Bool) {
        guard !finished, !cancelled, !blockingWaitStarted else { return }
        let result = waiter.wait(pid: pid, blocking: false)
        if result != .running {
            finish(result)
            return
        }
        guard afterExitEvent else { return }
        logger.notice("exit notified before reapable, pid=\(self.pid, privacy: .public); waiting")
        blockingWaitStarted = true
        let pid = pid
        let waiter = waiter
        blockingQueue.async { [self] in
            let result = waiter.wait(pid: pid, blocking: true)
            queue.async { self.finish(result) }
        }
    }

    private func finish(_ result: ChildWaitResult) {
        guard !finished, !cancelled else { return }
        let outcome: ReapOutcome
        switch result {
        case .exited(let rawStatus):
            outcome = ReapOutcome(exitCode: batty_wait_status_exit_code(rawStatus), reaped: true)
        case .gone(let error):
            logger.error("waitpid failed pid=\(self.pid, privacy: .public) errno=\(error, privacy: .public); reporting 255")
            outcome = ReapOutcome(exitCode: 255, reaped: false)
        case .running:
            return
        }
        finished = true
        stopObserving?()
        stopObserving = nil
        onReaped(outcome)
    }
}
