// LocalLogsHistoryGate.swift

import BelfryProtocol
import Foundation

/// Bounds the `log show` children every local Logs Pane runs at once, the same bound a Belfry
/// server puts on its own `show` requests. `log show` scans the on-disk archive, so two at once
/// is plenty.
@MainActor
public final class LocalLogsHistoryGate {
    public static let shared = LocalLogsHistoryGate()

    public let limit: Int
    private(set) var running = 0

    public init(limit: Int = LogsService.maxShowsPerHost) {
        self.limit = limit
    }

    /// Takes a slot; false when all `limit` are in use.
    func tryAcquire() -> Bool {
        guard running < limit else { return false }
        running += 1
        return true
    }

    func release() {
        running = max(0, running - 1)
    }
}
