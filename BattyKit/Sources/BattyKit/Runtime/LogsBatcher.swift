// LogsBatcher.swift

import Foundation

/// The bounded hand-off between a Logs source's pipe reader (the only producer) and its main-actor
/// flush (the only consumer). Past `capacity` the oldest entries are dropped and counted, so the
/// main actor's work per flush is bounded however fast `log` writes.
nonisolated final class LogsBatcher: @unchecked Sendable {
    static let maxPending = 2_000

    private let lock = NSLock()
    private let capacity: Int
    private var pending: [LogsEntry] = []
    private var dropped: UInt64 = 0

    init(capacity: Int = LogsBatcher.maxPending) {
        self.capacity = capacity
    }

    func append(_ entries: [LogsEntry], dropped extraDropped: UInt64 = 0) {
        lock.withLock {
            dropped = Self.sum(dropped, extraDropped)
            pending.append(contentsOf: entries)
            if pending.count > capacity {
                let excess = pending.count - capacity
                pending.removeFirst(excess)
                dropped = Self.sum(dropped, UInt64(excess))
            }
        }
    }

    func drain() -> (entries: [LogsEntry], dropped: UInt64) {
        lock.withLock {
            let result = (pending, dropped)
            pending = []
            dropped = 0
            return result
        }
    }

    private static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
    }
}
