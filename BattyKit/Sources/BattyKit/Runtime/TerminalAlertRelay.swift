// TerminalAlertRelay.swift

import Foundation
import HostProtocol

/// Hands a Tab the alerts that were found in its output, at most one hand-over
/// at a time, so a flood can't pile up on the main queue. A bridge can call it
/// under its own lock.
nonisolated final class TerminalAlertRelay: @unchecked Sendable {
    /// The least time between two hand-overs, as Ghostty has it between two
    /// notifications of a surface. Each can post a macOS notification.
    static let interval: Duration = .seconds(1)

    private let lock = NSLock()
    private let clock: any SchedulingClock
    /// Called when `take` has something, once until it is called. Must only queue.
    private let announce: @Sendable () -> Void
    /// At most one bell and the last notification wait.
    private var bell = false
    private var notification: TerminalAlert?
    private var isAnnounced = false
    /// The uptime at which `take` last had something.
    private var taken: Duration?
    private var waiting: Task<Void, Never>?
    private var closed = false

    init(clock: any SchedulingClock, announce: @escaping @Sendable () -> Void) {
        self.clock = clock
        self.announce = announce
    }

    deinit {
        waiting?.cancel()
    }

    func add(_ alerts: [TerminalAlert]) {
        guard !alerts.isEmpty else { return }
        let now = lock.withLock { () -> Bool in
            guard !closed else { return false }
            for alert in alerts {
                switch alert {
                case .bell: bell = true
                case .notification: notification = alert
                }
            }
            guard !isAnnounced else { return false }
            isAnnounced = true
            guard let taken, case let wait = taken + Self.interval - clock.uptime, wait > .zero else { return true }
            let (clock, announce) = (clock, announce)
            waiting = Task {
                await clock.sleep(for: wait)
                guard !Task.isCancelled else { return }
                announce()
            }
            return false
        }
        if now { announce() }
    }

    /// The alerts found since the last call.
    func take() -> [TerminalAlert] {
        lock.withLock {
            defer {
                bell = false
                notification = nil
                isAnnounced = false
                waiting?.cancel()
                waiting = nil
            }
            guard bell || notification != nil else { return [] }
            taken = clock.uptime
            return (bell ? [.bell] : []) + (notification.map { [$0] } ?? [])
        }
    }

    /// The Tab is gone, or Batty quits: nothing is handed over any more.
    func close() {
        lock.withLock {
            closed = true
            bell = false
            notification = nil
            waiting?.cancel()
            waiting = nil
        }
    }
}
