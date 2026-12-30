// MainQueueProgressGuard.swift

import Foundation

package nonisolated struct ProgressGuardScheduler: Sendable {
    package let after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    package let onMain: @Sendable (@escaping @Sendable () -> Void) -> Void

    package static let live = ProgressGuardScheduler(
        after: { interval, work in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval, execute: work)
        },
        onMain: { work in DispatchQueue.main.async(execute: work) }
    )
}

/// Records timers and main-queue blocks instead of scheduling them, so the
/// guard's own tests step through intervals without real time passing.
package nonisolated final class ManualProgressGuardScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var timers: [@Sendable () -> Void] = []
    private var mainBlocks: [@Sendable () -> Void] = []
    private var timerWaiters: [CheckedContinuation<Void, Never>] = []

    package init() {}

    package var scheduler: ProgressGuardScheduler {
        ProgressGuardScheduler(
            after: { [self] _, work in
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    timers.append(work)
                    defer { timerWaiters.removeAll() }
                    return timerWaiters
                }
                waiters.forEach { $0.resume() }
            },
            onMain: { [self] work in lock.withLock { mainBlocks.append(work) } }
        )
    }

    package var pendingTimerCount: Int { lock.withLock { timers.count } }
    package var pendingMainCount: Int { lock.withLock { mainBlocks.count } }

    /// Returns once a timer is pending, so a test knows a guard armed on
    /// another task before it steps the guard.
    package func waitForPendingTimer() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let pending = lock.withLock { () -> Bool in
                if !timers.isEmpty { return true }
                timerWaiters.append(continuation)
                return false
            }
            if pending { continuation.resume() }
        }
    }

    package func fireTimers() {
        let due = lock.withLock { () -> [@Sendable () -> Void] in
            defer { timers.removeAll() }
            return timers
        }
        due.forEach { $0() }
    }

    /// Drains the main queue: runs blocks until none is left, including the
    /// ones they post.
    package func runMainBlocks() {
        while runNextMainBlock() {}
    }

    /// Runs the oldest main block only. False when there was none.
    @discardableResult
    package func runNextMainBlock() -> Bool {
        let next = lock.withLock { mainBlocks.isEmpty ? nil : mainBlocks.removeFirst() }
        next?()
        return next != nil
    }
}

package nonisolated struct ProgressGuardExpiry: Sendable {
    package let progress: Int
    package let backloggedIntervals: Int
}

/// Hang guard for waits whose steps run on the main queue. A one-shot
/// wall-clock guard cannot tell "the main queue is a minute deep" from
/// "the awaited event was lost", so this one expires only after two
/// consecutive `bound` intervals in which `progress()` did not advance
/// **and** a sentinel posted to `DispatchQueue.main` at the start of the
/// interval ran `drainsPerInterval` times, re-posting itself each time, so
/// the queue drained that often. A step that hops to the main actor goes to
/// the back of the queue, so each drain is room for one more hop. An
/// interval whose sentinel has not finished is counted as backlogged and
/// the guard re-arms. Two strikes, not one, cover a step stamped just
/// before its successor hop was enqueued. See `docs/async-test-seams.md` §4.
package nonisolated final class MainQueueProgressGuard: @unchecked Sendable {
    package static let drainsPerInterval = 4

    private let lock = NSLock()
    private let bound: TimeInterval
    private let scheduler: ProgressGuardScheduler
    private let progress: @Sendable () -> Int
    private let onExpire: @Sendable (ProgressGuardExpiry) -> Void

    private var cancelled = false
    private var expired = false
    private var lastProgress = 0
    private var strikes = 0
    private var backloggedIntervals = 0
    private var sentinelGeneration = 0
    private var sentinelRan = false

    package init(
        bound: TimeInterval = TestBounds.hangGuard,
        scheduler: ProgressGuardScheduler = .live,
        progress: @escaping @Sendable () -> Int,
        onExpire: @escaping @Sendable (ProgressGuardExpiry) -> Void
    ) {
        self.bound = bound
        self.scheduler = scheduler
        self.progress = progress
        self.onExpire = onExpire
    }

    package func arm() {
        let current = progress()
        lock.withLock { lastProgress = current }
        postSentinel()
        scheduleTimer()
    }

    package func cancel() {
        lock.withLock { cancelled = true }
    }

    private func postSentinel() {
        let generation = lock.withLock { () -> Int in
            sentinelGeneration += 1
            sentinelRan = false
            return sentinelGeneration
        }
        postDrain(generation: generation, remaining: Self.drainsPerInterval)
    }

    private func postDrain(generation: Int, remaining: Int) {
        scheduler.onMain { [self] in
            let postsAgain = lock.withLock { () -> Bool in
                guard sentinelGeneration == generation, !cancelled, !expired else { return false }
                if remaining > 1 { return true }
                sentinelRan = true
                return false
            }
            if postsAgain { postDrain(generation: generation, remaining: remaining - 1) }
        }
    }

    private func scheduleTimer() {
        scheduler.after(bound) { [self] in tick() }
    }

    private enum Decision {
        case stop
        case rearm(newSentinel: Bool)
        case expire(ProgressGuardExpiry)
    }

    private func tick() {
        let current = progress()
        let decision = lock.withLock { () -> Decision in
            if cancelled || expired { return .stop }
            if current != lastProgress {
                lastProgress = current
                strikes = 0
                return .rearm(newSentinel: true)
            }
            if !sentinelRan {
                backloggedIntervals += 1
                return .rearm(newSentinel: false)
            }
            strikes += 1
            if strikes >= 2 {
                expired = true
                return .expire(ProgressGuardExpiry(progress: current, backloggedIntervals: backloggedIntervals))
            }
            return .rearm(newSentinel: true)
        }
        switch decision {
        case .stop:
            return
        case .rearm(let newSentinel):
            if newSentinel { postSentinel() }
            scheduleTimer()
        case .expire(let expiry):
            onExpire(expiry)
        }
    }
}

/// `nil` only after two `bound` intervals in which the main queue drained,
/// `progress` did not advance and `operation` still had not finished, after
/// cancelling it.
/// `awaitBoundedValue` forwards here.
package nonisolated func awaitMainQueueBoundedValue<T: Sendable>(
    bound: TimeInterval = TestBounds.hangGuard,
    scheduler: ProgressGuardScheduler = .live,
    progress: @escaping @Sendable () -> Int = { 0 },
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let once = ResumeOnce(continuation)
        let operationTask = TaskBox()
        let hangGuard = MainQueueProgressGuard(
            bound: bound,
            scheduler: scheduler,
            progress: progress,
            onExpire: { _ in
                once.resume(nil)
                operationTask.cancel()
            }
        )
        once.setOnResumed { hangGuard.cancel() }
        hangGuard.arm()
        operationTask.set(Task {
            let value = await operation()
            once.resume(value)
        })
    }
}

private nonisolated final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
