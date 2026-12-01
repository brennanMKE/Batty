// HeartbeatMonitor.swift

import Foundation

/// When to send a heartbeat and when the peer counts as gone. Times are
/// passed in, so tests need no clock.
public nonisolated struct HeartbeatMonitor: Sendable, Equatable {
    public let interval: TimeInterval
    public let missLimit: Int
    private var lastReceived: Date
    private var lastSent: Date?

    public init(interval: TimeInterval = 5, missLimit: Int = 3, now: Date) {
        self.interval = interval
        self.missLimit = missLimit
        self.lastReceived = now
    }

    public mutating func received(at now: Date) {
        lastReceived = now
    }

    public mutating func sent(at now: Date) {
        lastSent = now
    }

    /// True when a heartbeat should go out now.
    public func due(at now: Date) -> Bool {
        guard let lastSent else { return true }
        return now.timeIntervalSince(lastSent) >= interval
    }

    /// True once `missLimit` intervals have passed with nothing received.
    public func isDead(at now: Date) -> Bool {
        now.timeIntervalSince(lastReceived) >= interval * Double(missLimit)
    }
}
