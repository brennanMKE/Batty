// HeartbeatMonitor.swift

import Foundation

/// When to send a heartbeat and when the peer counts as gone. Only heartbeats
/// that were sent and not answered count against the peer, never time that
/// merely passed: both processes can stand still with one on its way. Times are uptime, which stops while the Mac
/// sleeps, and are passed in, so tests need no clock.
public nonisolated struct HeartbeatMonitor: Sendable, Equatable {
    public let interval: Duration
    public let missLimit: Int
    private var lastSent: Duration?
    private var unanswered = 0
    /// When the oldest heartbeat still without an answer was sent.
    private var unansweredSince: Duration?

    public init(interval: Duration = .seconds(5), missLimit: Int = 3) {
        self.interval = interval
        self.missLimit = missLimit
    }

    /// Anything the peer sends counts as an answer.
    public mutating func received() {
        unanswered = 0
        unansweredSince = nil
    }

    public mutating func sent(at now: Duration) {
        lastSent = now
        unanswered += 1
        if unansweredSince == nil { unansweredSince = now }
    }

    /// True when a heartbeat should go out now.
    public func due(at now: Duration) -> Bool {
        guard let lastSent else { return true }
        return now - lastSent >= interval
    }

    /// How long the peer has owed an answer; zero when it owes none.
    public func silence(at now: Duration) -> Duration {
        unansweredSince.map { now - $0 } ?? .zero
    }

    /// True once `missLimit` heartbeats in a row have no answer and the last
    /// of them had a full interval to get one.
    public func isDead(at now: Duration) -> Bool {
        unanswered >= missLimit && due(at: now)
    }
}
