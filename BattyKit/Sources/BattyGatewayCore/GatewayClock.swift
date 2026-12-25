// GatewayClock.swift

import Foundation

/// The time the gateway waits on: data backoff and linger, and an address's time to answer.
/// Tests inject one they advance by hand.
public nonisolated protocol GatewayClock: Sendable {
    /// Returns early when the calling task is cancelled; callers check
    /// `Task.isCancelled`.
    func sleep(for duration: Duration) async
    /// When a data connection opened and ended, for the backoff's health check, and when an
    /// address answered.
    var now: Date { get }
    /// Time this Mac was awake: how long a server gave no answer.
    var uptime: Duration { get }
}

public nonisolated struct ContinuousGatewayClock: GatewayClock {
    public init() {}

    public func sleep(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    public var now: Date { Date() }

    public var uptime: Duration { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) }
}

public nonisolated enum GatewayDataBackoff {
    /// A connection resets the schedule only if it delivered a payload and
    /// stayed up this long.
    public static let healthyAfter: Duration = .seconds(10)

    /// 1, 2, 4, 8, 16, then 30 seconds for attempt 1, 2 and so on. The same
    /// schedule as BattyKit's `RemoteRetryPolicy.backoffDelay` and
    /// `RemoteTerminalBridge.backoff`, which this target can't import.
    public static func delay(attempt: Int) -> Duration {
        let exponent = max(attempt - 1, 0)
        return exponent >= 5 ? .seconds(30) : .seconds(1 << exponent)
    }
}
