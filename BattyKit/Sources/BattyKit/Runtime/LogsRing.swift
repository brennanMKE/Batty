// LogsRing.swift

import Foundation

/// The newest `capacity` rows of a Logs Pane. Marker rows count toward the capacity.
nonisolated struct LogsRing {
    static let capacity = 5_000

    let capacity: Int
    private(set) var rows: [LogsRow] = []
    private var nextID: UInt64 = 0

    init(capacity: Int = LogsRing.capacity) {
        self.capacity = capacity
    }

    mutating func append(_ entries: [LogsEntry], dropped: UInt64) {
        if dropped > 0 {
            add(.skipped(dropped))
        }
        for entry in entries {
            add(.record(entry))
        }
        trim()
    }

    mutating func appendGap() {
        add(.gap)
        trim()
    }

    mutating func appendDisconnected() {
        add(.disconnected)
        trim()
    }

    mutating func removeAll() {
        rows.removeAll()
    }

    private mutating func add(_ kind: LogsRow.Kind) {
        rows.append(LogsRow(id: nextID, kind: kind))
        nextID &+= 1
    }

    private mutating func trim() {
        let excess = rows.count - capacity
        if excess > 0 {
            rows.removeFirst(excess)
        }
    }
}
