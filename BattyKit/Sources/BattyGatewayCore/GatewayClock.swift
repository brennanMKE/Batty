// GatewayClock.swift

import Foundation

/// The time the gateway's data subscriptions wait on: backoff and linger.
/// Tests inject one they advance by hand.
public nonisolated protocol GatewayClock: Sendable {
    /// Returns early when the calling task is cancelled; callers check
    /// `Task.isCancelled`.
    func sleep(for duration: Duration) async
}

public nonisolated struct ContinuousGatewayClock: GatewayClock {
    public init() {}

    public func sleep(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

public nonisolated enum GatewayDataBackoff {
    /// 1, 2, 4, 8, 16, then 30 seconds for attempt 1, 2 and so on. The same
    /// schedule as BattyKit's `RemoteRetryPolicy.backoffDelay` and
    /// `RemoteTerminalBridge.backoff`, which this target can't import.
    public static func delay(attempt: Int) -> Duration {
        let exponent = max(attempt - 1, 0)
        return exponent >= 5 ? .seconds(30) : .seconds(1 << exponent)
    }
}
