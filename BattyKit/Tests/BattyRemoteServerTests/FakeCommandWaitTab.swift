// FakeCommandWaitTab.swift

@testable import BattyHostTestSupport
import Foundation
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

/// A ``CommandWaitTab`` around a real ``CommandRunTracker``: the test drives
/// the tracker's transitions instead of a live shell.
@MainActor
final class FakeCommandWaitTab: CommandWaitTab {
    let run: CommandRunTracker
    private(set) var armed: String?
    private(set) var armCount = 0
    private var closedObservers: [UUID: () -> Void] = [:]
    private var armedWaiters: [CheckedContinuation<Void, Never>] = []
    private var observedWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(clock: any SchedulingClock = TestClock()) {
        self.run = CommandRunTracker(clock: clock)
    }

    var runObserverCount: Int { run.observerCount }
    var closedObserverCount: Int { closedObservers.count }

    /// Every call, in order, so a test can tell what was armed first.
    private(set) var calls: [String] = []

    func armCommandExitNotice(for command: String) {
        calls.append("exitNotice:\(command)")
    }

    func armCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
        calls.append("command:\(line)")
        armed = line
        armCount += 1
        run.beginTyped(command: line)
        let waiters = armedWaiters
        armedWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once ``armCommand(_:events:)`` has run.
    func waitUntilArmed() async {
        if armed != nil { return }
        await withCheckedContinuation { armedWaiters.append($0) }
    }

    /// Returns once `count` run observers are installed.
    func waitUntilObserved(_ count: Int = 1) async {
        if run.observerCount >= count { return }
        await withCheckedContinuation { observedWaiters.append((count, $0)) }
    }

    var commandRunPhase: CommandRunPhase { run.phase }

    func addCommandRunObserver(_ observer: @escaping (CommandRunPhase) -> Void) -> UUID {
        let id = run.addObserver(observer)
        let ready = observedWaiters.filter { run.observerCount >= $0.count }
        observedWaiters.removeAll { run.observerCount >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
        return id
    }

    func removeCommandRunObserver(_ id: UUID) {
        run.removeObserver(id)
    }

    func addClosedObserver(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        closedObservers[id] = handler
        return id
    }

    func removeClosedObserver(_ id: UUID) {
        closedObservers.removeValue(forKey: id)
    }

    func fireWillType() { run.willType() }
    func fireRefused() { run.deliveryFailed() }
    func fireAbandoned() { run.deliveryFailed() }

    func fireFinished(_ exitCode: Int?, _ durationNanos: UInt64) {
        run.commandFinished(exitCode: exitCode, durationNanos: durationNanos)
    }

    func fireClosed() {
        for handler in Array(closedObservers.values) { handler() }
    }
}
