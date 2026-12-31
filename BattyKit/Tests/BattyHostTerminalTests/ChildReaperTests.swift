// ChildReaperTests.swift

@testable import BattyHostTerminals
@testable import BattyHostTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// Answers each `wait` from a script per kind (non-blocking, blocking) and
/// records the calls. An exhausted script answers `.running`.
nonisolated final class ScriptedChildWaiter: ChildWaiting, @unchecked Sendable {
    private let lock = NSLock()
    private var nonBlocking: [ChildWaitResult]
    private var blockingResults: [ChildWaitResult]
    private var recorded: [Bool] = []

    init(nonBlocking: [ChildWaitResult], blocking: [ChildWaitResult] = []) {
        self.nonBlocking = nonBlocking
        self.blockingResults = blocking
    }

    func wait(pid: pid_t, blocking: Bool) -> ChildWaitResult {
        lock.withLock {
            recorded.append(blocking)
            if blocking {
                return blockingResults.isEmpty ? .running : blockingResults.removeFirst()
            }
            return nonBlocking.isEmpty ? .running : nonBlocking.removeFirst()
        }
    }

    /// `true` for a blocking call.
    var calls: [Bool] {
        lock.withLock { recorded }
    }
}

/// An exit observer the test fires by hand.
nonisolated final class ManualProcessExitObserver: ProcessExitObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var queue: DispatchQueue?
    private var stopped = false

    func observeExit(of pid: pid_t, on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.withLock {
            self.handler = handler
            self.queue = queue
        }
        return { [self] in lock.withLock { stopped = true } }
    }

    /// Delivers the exit event on the observer's queue, as a dispatch source
    /// would, unless it was stopped.
    /// `evenIfStopped` stands in for an event already in flight when the
    /// observer stopped.
    func fire(evenIfStopped: Bool = false) {
        let (handler, queue) = lock.withLock { (stopped && !evenIfStopped ? nil : self.handler, self.queue) }
        guard let handler, let queue else { return }
        queue.async(execute: handler)
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

nonisolated struct ChildReaperTests {
    private let pid: pid_t = 4242

    private func reap(_ waiter: ScriptedChildWaiter, _ observer: ManualProcessExitObserver, fire: Bool = true) async -> (ReapOutcome, DispatchQueue)? {
        let queue = DispatchQueue(label: "ChildReaperTests")
        let outcomes = AsyncMailbox<ReapOutcome>()
        _ = ChildReaper.watch(pid: pid, queue: queue, waiter: waiter, exitObserver: observer) { outcomes.put($0) }
        if fire { observer.fire() }
        guard let outcome = await outcomes.next() else { return nil }
        return (outcome, queue)
    }

    @Test func exitEventBeforeReapableFallsBackToABlockingWait() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .running], blocking: [.exited(rawStatus: 3 << 8)])
        let observer = ManualProcessExitObserver()
        let (outcome, _) = try #require(await reap(waiter, observer))
        #expect(outcome == ReapOutcome(exitCode: 3, reaped: true))
        #expect(waiter.calls == [false, false, true])
        #expect(observer.isStopped)
    }

    @Test func childAlreadyExitedIsReapedByTheInitialCheck() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.exited(rawStatus: 0)])
        let observer = ManualProcessExitObserver()
        let (outcome, _) = try #require(await reap(waiter, observer, fire: false))
        #expect(outcome == ReapOutcome(exitCode: 0, reaped: true))
        #expect(waiter.calls == [false])
        #expect(observer.isStopped)
    }

    @Test func exitIsReportedOnceWhenTheInitialCheckAndTheEventBothSeeIt() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.exited(rawStatus: 5 << 8), .exited(rawStatus: 5 << 8)])
        let queue = DispatchQueue(label: "ChildReaperTests.once")
        let outcomes = LockedOutcomes()
        let observer = ManualProcessExitObserver()
        let reported = AsyncMailbox<Void>()
        _ = ChildReaper.watch(pid: pid, queue: queue, waiter: waiter, exitObserver: observer) { outcome in
            outcomes.append(outcome)
            reported.put(())
        }
        // Queued before the initial check runs, so the event check would
        // see the child too if the reaper didn't stop after one report.
        queue.async { observer.fire(evenIfStopped: true) }
        #expect(await reported.next() != nil)
        queue.sync {}
        queue.sync {}
        #expect(outcomes.value == [ReapOutcome(exitCode: 5, reaped: true)])
    }

    @Test func echildOnTheExitEventReports255() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .gone(errno: ECHILD)])
        let (outcome, _) = try #require(await reap(waiter, ManualProcessExitObserver()))
        #expect(outcome == ReapOutcome(exitCode: 255, reaped: false))
        #expect(waiter.calls == [false, false])
    }

    @Test func echildFromTheBlockingWaitReports255() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .running], blocking: [.gone(errno: ECHILD)])
        let (outcome, _) = try #require(await reap(waiter, ManualProcessExitObserver()))
        #expect(outcome == ReapOutcome(exitCode: 255, reaped: false))
        #expect(waiter.calls == [false, false, true])
    }

    @Test func signalledChildReports128PlusTheSignal() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .exited(rawStatus: SIGHUP)])
        let (outcome, _) = try #require(await reap(waiter, ManualProcessExitObserver()))
        #expect(outcome == ReapOutcome(exitCode: 128 + SIGHUP, reaped: true))
    }

    @Test func cancelBeforeTheExitEventSuppressesTheReport() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .exited(rawStatus: 0)])
        let observer = ManualProcessExitObserver()
        let queue = DispatchQueue(label: "ChildReaperTests.cancel")
        let outcomes = LockedOutcomes()
        let reaper = ChildReaper.watch(pid: pid, queue: queue, waiter: waiter, exitObserver: observer) { outcomes.append($0) }
        queue.sync {}
        let callsBeforeCancel = waiter.calls
        reaper.cancel()
        queue.sync {}
        observer.fire(evenIfStopped: true)
        queue.sync {}
        #expect(outcomes.value.isEmpty)
        #expect(waiter.calls == callsBeforeCancel)
        #expect(observer.isStopped)
    }
}

/// A real PTY child through the live waiter and observer.
@Suite(.auditsSignals)
nonisolated struct ChildReaperProcessTests {
    @Test func realChildIsReapedWithItsExitCode() async throws {
        let spec = SpawnSpec(path: "/bin/sh", argv: ["sh", "-c", "exit 6"], env: ["PATH": "/usr/bin:/bin"], cwd: "/", cols: 80, rows: 24)
        let child = try ShimPTYSpawner().spawn(spec, xpixel: 0, ypixel: 0)
        SpawnedProcessRegistry.register(child.pid, ownGroup: true)
        defer { close(child.masterFD) }
        let outcomes = AsyncMailbox<ReapOutcome>()
        let reaper = ChildReaper.watch(pid: child.pid, queue: DispatchQueue(label: "ChildReaperProcessTests")) { outcomes.put($0) }
        let outcome = await outcomes.next()
        withExtendedLifetime(reaper) {}
        #expect(outcome == ReapOutcome(exitCode: 6, reaped: true))
        SpawnedProcessRegistry.markReaped(child.pid)
        #expect(waitpid(child.pid, nil, WNOHANG) == -1 && errno == ECHILD)
    }
}

nonisolated struct ProcessChildWatcherTests {
    @Test func reportsTheExitWhenNotifiedBeforeReapable() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .running], blocking: [.exited(rawStatus: 9 << 8)])
        let observer = ManualProcessExitObserver()
        let codes = AsyncMailbox<Int32>()
        let work = ProcessChildWatcher(waiter: waiter, exitObserver: observer).watch(pid: 77, queue: DispatchQueue(label: "ProcessChildWatcherTests")) { codes.put($0) }
        observer.fire()
        let code = await codes.next()
        withExtendedLifetime(work) {}
        #expect(code == 9)
    }

    @Test func cancelledWatchReportsNothing() async throws {
        let waiter = ScriptedChildWaiter(nonBlocking: [.running, .exited(rawStatus: 0)])
        let observer = ManualProcessExitObserver()
        let queue = DispatchQueue(label: "ProcessChildWatcherTests.cancel")
        let codes = LockedCodes()
        let work = ProcessChildWatcher(waiter: waiter, exitObserver: observer).watch(pid: 78, queue: queue) { codes.append($0) }
        queue.sync {}
        work.cancel()
        queue.sync {}
        observer.fire(evenIfStopped: true)
        queue.sync {}
        #expect(codes.value.isEmpty)
        #expect(observer.isStopped)
    }
}

nonisolated final class LockedOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ReapOutcome] = []

    func append(_ item: ReapOutcome) {
        lock.withLock { items.append(item) }
    }

    var value: [ReapOutcome] {
        lock.withLock { items }
    }
}

nonisolated final class LockedCodes: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int32] = []

    func append(_ item: Int32) {
        lock.withLock { items.append(item) }
    }

    var value: [Int32] {
        lock.withLock { items }
    }
}
