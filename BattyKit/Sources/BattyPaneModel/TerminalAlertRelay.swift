// TerminalAlertRelay.swift

import Foundation
import HostProtocol
import BattySystemSupport

/// Hands a Tab the alerts that were found in its output, at most one hand-over
/// at a time, so a flood can't pile up on the main queue. A bridge can call it
/// under its own lock.
nonisolated package final class TerminalAlertRelay: @unchecked Sendable {
    /// The least time between two hand-overs of bells. Several are one bell.
    static let bellInterval: Duration = .seconds(1)

    private let lock = NSLock()
    private let clock: any SchedulingClock
    /// Called when `take` has something, once until it is called. Must only queue.
    private let announce: @Sendable () -> Void
    private var bell = false
    /// The uptime at which `take` last had a bell.
    private var bellTaken: Duration?
    private var flood = AlertFlood()
    /// Notifications that may go, in order.
    private var ready: [TerminalAlert] = []
    private var isAnnounced = false
    /// Wakes for a bell or notification that isn't due yet.
    private var waiting: (until: Duration, task: Task<Void, Never>)?
    private var closed = false

    package init(clock: any SchedulingClock, announce: @escaping @Sendable () -> Void) {
        self.clock = clock
        self.announce = announce
    }

    deinit {
        waiting?.task.cancel()
    }

    package func add(_ alerts: [TerminalAlert]) {
        guard !alerts.isEmpty else { return }
        let announces = lock.withLock { () -> Bool in
            guard !closed else { return false }
            let now = clock.uptime
            if let held = flood.release(at: now) { ready.append(held) }
            for alert in alerts {
                switch alert {
                case .bell: bell = true
                case .notification: if flood.passes(alert, at: now) { ready.append(alert) }
                }
            }
            return announcesLocked(at: now)
        }
        if announces { announce() }
    }

    /// What may go now.
    package func take() -> [TerminalAlert] {
        lock.withLock {
            isAnnounced = false
            let now = clock.uptime
            var taken: [TerminalAlert] = []
            if bell {
                bell = false
                bellTaken = now
                taken.append(.bell)
            }
            taken += ready
            ready = []
            if let held = flood.release(at: now) { taken.append(held) }
            if !closed { _ = announcesLocked(at: now) }
            return taken
        }
    }

    /// The Tab is gone, or Batty quits: nothing is handed over any more.
    package func close() {
        lock.withLock {
            closed = true
            bell = false
            ready = []
            flood = AlertFlood()
            waiting?.task.cancel()
            waiting = nil
        }
    }

    /// Under the lock. True when `announce` has to be called now; what isn't due
    /// yet gets a task that comes back.
    private func announcesLocked(at now: Duration) -> Bool {
        guard !isAnnounced else { return false }
        let bellDue = bell ? (bellTaken.map { $0 + Self.bellInterval } ?? now) : nil
        if !ready.isEmpty || bellDue.map({ $0 <= now }) == true {
            isAnnounced = true
            waiting?.task.cancel()
            waiting = nil
            return true
        }
        guard let next = [bellDue, flood.due].compactMap({ $0 }).min() else {
            waiting?.task.cancel()
            waiting = nil
            return false
        }
        guard waiting?.until != next else { return false }
        waiting?.task.cancel()
        let clock = clock
        waiting = (next, Task { [weak self] in
            await clock.sleep(uptime: next - now)
            guard !Task.isCancelled else { return }
            self?.wake(from: next)
        })
        return false
    }

    private func wake(from due: Duration) {
        let announces = lock.withLock { () -> Bool in
            guard !closed, waiting?.until == due else { return false }
            waiting = nil
            let now = clock.uptime
            if let held = flood.release(at: now) { ready.append(held) }
            return announcesLocked(at: now)
        }
        if announces { announce() }
    }
}
