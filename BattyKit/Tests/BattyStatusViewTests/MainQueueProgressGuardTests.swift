// MainQueueProgressGuardTests.swift

@testable import BattyKitTestSupport
import Foundation
import Testing

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    func bump() { lock.withLock { value += 1 } }
}

private nonisolated final class ExpiryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ProgressGuardExpiry] = []
    var all: [ProgressGuardExpiry] { lock.withLock { entries } }
    func append(_ expiry: ProgressGuardExpiry) { lock.withLock { entries.append(expiry) } }
}

private nonisolated func makeGuard(
    _ manual: ManualProgressGuardScheduler,
    progress: Counter,
    log: ExpiryLog
) -> MainQueueProgressGuard {
    MainQueueProgressGuard(
        bound: 60,
        scheduler: manual.scheduler,
        progress: { progress.current },
        onExpire: { log.append($0) }
    )
}

nonisolated struct MainQueueProgressGuardTests {
    /// One interval: the main queue drains, then the timer fires.
    private func quietInterval(_ manual: ManualProgressGuardScheduler) {
        manual.runMainBlocks()
        manual.fireTimers()
    }

    @Test func expiresAfterTwoQuietIntervalsWithADrainedMainQueue() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let progressGuard = makeGuard(manual, progress: Counter(), log: log)
        progressGuard.arm()

        quietInterval(manual)
        #expect(log.all.isEmpty)
        quietInterval(manual)
        #expect(log.all.count == 1)
        #expect(manual.pendingTimerCount == 0)
    }

    @Test func reArmsWhileTheMainQueueIsBacklogged() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let progressGuard = makeGuard(manual, progress: Counter(), log: log)
        progressGuard.arm()

        for _ in 0..<10 {
            manual.fireTimers()
        }
        #expect(log.all.isEmpty)
        #expect(manual.pendingTimerCount == 1)

        quietInterval(manual)
        #expect(log.all.isEmpty)
        quietInterval(manual)
        #expect(log.all.map(\.backloggedIntervals) == [10])
    }

    @Test func anIntervalIsQuietOnlyAfterEveryDrain() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let progressGuard = makeGuard(manual, progress: Counter(), log: log)
        progressGuard.arm()

        for _ in 1..<MainQueueProgressGuard.drainsPerInterval {
            #expect(manual.runNextMainBlock())
        }
        manual.fireTimers()
        #expect(manual.pendingMainCount == 1, "still the first interval's sentinel")

        #expect(manual.runNextMainBlock())
        #expect(manual.pendingMainCount == 0)
        manual.fireTimers()
        #expect(log.all.isEmpty)

        quietInterval(manual)
        #expect(log.all.map(\.backloggedIntervals) == [1])
    }

    @Test func progressResetsTheStrikeCount() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let counter = Counter()
        let progressGuard = makeGuard(manual, progress: counter, log: log)
        progressGuard.arm()

        quietInterval(manual)
        counter.bump()
        quietInterval(manual)
        quietInterval(manual)
        #expect(log.all.isEmpty)
        quietInterval(manual)
        #expect(log.all.map(\.progress) == [1])
    }

    @Test func cancelStopsFurtherTimersAndExpiry() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let progressGuard = makeGuard(manual, progress: Counter(), log: log)
        progressGuard.arm()

        quietInterval(manual)
        progressGuard.cancel()
        quietInterval(manual)
        quietInterval(manual)
        #expect(log.all.isEmpty)
        #expect(manual.pendingTimerCount == 0)
    }

    @Test func expiresOnlyOnce() {
        let manual = ManualProgressGuardScheduler()
        let log = ExpiryLog()
        let progressGuard = makeGuard(manual, progress: Counter(), log: log)
        progressGuard.arm()

        for _ in 0..<6 {
            quietInterval(manual)
        }
        #expect(log.all.count == 1)
    }

    @Test func awaitMainQueueBoundedValueReturnsNilOnlyAfterTwoDrainedQuietIntervals() async {
        let manual = ManualProgressGuardScheduler()
        let gate = HeldGate()
        defer { gate.release() }
        let result = Task { await awaitMainQueueBoundedValue(scheduler: manual.scheduler) { await gate.wait(); return 1 } }
        await manual.waitForPendingTimer()

        manual.fireTimers()
        manual.fireTimers()
        quietInterval(manual)
        quietInterval(manual)
        #expect(await result.value == nil)
    }

    @Test func awaitMainQueueBoundedValueGoesOnWhileProgressAdvances() async {
        let manual = ManualProgressGuardScheduler()
        let gate = HeldGate()
        defer { gate.release() }
        let counter = Counter()
        let result = Task {
            await awaitMainQueueBoundedValue(scheduler: manual.scheduler, progress: { counter.current }) { await gate.wait(); return 1 }
        }
        await manual.waitForPendingTimer()

        for _ in 0..<5 {
            counter.bump()
            quietInterval(manual)
            #expect(manual.pendingTimerCount == 1, "still waiting")
        }
        quietInterval(manual)
        #expect(manual.pendingTimerCount == 1, "one interval without progress")
        quietInterval(manual)
        #expect(manual.pendingTimerCount == 0)
        #expect(await result.value == nil)
    }

    /// A task that asks a server without end is given up, although each question counts as progress.
    @Test func questionsWithoutEndAreGivenUp() async {
        let manual = ManualProgressGuardScheduler()
        let gate = HeldGate()
        defer { gate.release() }
        let calls = RunCallProxy { _ in .success(.done) }
        let ask = { _ = try? await calls.call(.servers) }
        await ask()
        let progress = calls.progressOfOneWait(limit: 3)
        let result = Task {
            await awaitMainQueueBoundedValue(scheduler: manual.scheduler, progress: progress) { await gate.wait(); return 1 }
        }
        await manual.waitForPendingTimer()

        for _ in 0..<4 {
            await ask()
            quietInterval(manual)
            #expect(manual.pendingTimerCount == 1, "still waiting")
        }
        await ask()
        quietInterval(manual)
        #expect(manual.pendingTimerCount == 0)
        #expect(await result.value == nil)
    }

    @Test func awaitMainQueueBoundedValueReturnsAFinishedValue() async {
        let manual = ManualProgressGuardScheduler()
        #expect(await awaitMainQueueBoundedValue(scheduler: manual.scheduler) { 7 } == 7)
    }
}

/// An operation that stays suspended until the test releases it.
private nonisolated final class HeldGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }
}
