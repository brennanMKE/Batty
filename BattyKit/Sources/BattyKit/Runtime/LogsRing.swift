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

    var isFull: Bool {
        rows.count >= capacity
    }

    // MARK: History

    /// The time span a load at `anchor` asks for, nil when the marker is gone.
    ///
    /// `.top` ends at the oldest record (or `topReach`, the start of the last top load that reached
    /// all the way back, if earlier; or `now` with no records) and reaches back `window`. A marker's
    /// span runs from the record above it to the record below it (or `now`).
    func historyWindow(for anchor: LogsHistoryAnchor, now: Date, topReach: Date?,
                       window: TimeInterval = LogsHistory.windowInterval) -> (since: Date, until: Date)? {
        switch anchor {
        case .top:
            var until = rows.lazy.compactMap(\.entry).first?.time ?? now
            if let topReach, topReach < until { until = topReach }
            return (until.addingTimeInterval(-window), until)
        case .marker(let id):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
            let until = rows[(index + 1)...].lazy.compactMap(\.entry).first?.time ?? now
            let since = rows[..<index].reversed().lazy.compactMap(\.entry).first?.time ?? until.addingTimeInterval(-window)
            return (since, until)
        }
    }

    /// Merges a history answer: drops entries outside `[since, until)` and those already in the
    /// ring, then inserts the rest in order at `anchor`. A top load is limited to the room left;
    /// a marker load is trimmed from the front as usual, and removes the marker when the answer
    /// reached back to the start of the marker's span (`olderLeftOut == 0` and `reachedStart`,
    /// which is false once a refused window was narrowed).
    mutating func insertHistory(_ entries: [LogsEntry], anchor: LogsHistoryAnchor, since: Date, until: Date,
                                olderLeftOut: UInt64, reachedStart: Bool = true) -> LogsHistoryMerge {
        let index: Int
        switch anchor {
        case .top:
            index = 0
        case .marker(let id):
            guard let found = rows.firstIndex(where: { $0.id == id }) else {
                return LogsHistoryMerge(anchorGone: true)
            }
            index = found
        }
        let known = keys(around: index, isTop: anchor == .top, since: since, until: until)
        var fresh = entries.filter { $0.time >= since && $0.time < until && !known.contains($0.historyKey) }
        var leftOut = olderLeftOut
        if anchor == .top {
            let room = max(0, capacity - rows.count)
            if fresh.count > room {
                leftOut = Self.sum(leftOut, UInt64(fresh.count - room))
                fresh = Array(fresh.suffix(room))
            }
        }
        let newRows = fresh.map { entry -> LogsRow in
            defer { nextID &+= 1 }
            return LogsRow(id: nextID, kind: .record(entry))
        }
        var merge = LogsHistoryMerge(inserted: newRows.count, firstInsertedID: newRows.first?.id, leftOut: leftOut)
        switch anchor {
        case .top:
            rows.insert(contentsOf: newRows, at: 0)
        case .marker:
            rows.insert(contentsOf: newRows, at: index + 1)
            if olderLeftOut == 0, reachedStart {
                rows.remove(at: index)
                merge.markerFilled = true
            }
            trim()
        }
        return merge
    }

    /// Keys of the records near `index` whose time is in the window, with a second of slack for
    /// `log`'s small out-of-order output across processes. Scans outward and stops past the window,
    /// so a load never hashes the whole ring.
    private func keys(around index: Int, isTop: Bool, since: Date, until: Date) -> Set<LogsEntryKey> {
        let low = since.addingTimeInterval(-1)
        let high = until.addingTimeInterval(1)
        var keys = Set<LogsEntryKey>()
        let below = isTop ? index : index + 1
        for row in rows[below...] {
            guard let entry = row.entry else { continue }
            if entry.time > high { break }
            if entry.time >= low { keys.insert(entry.historyKey) }
        }
        if !isTop {
            for row in rows[..<index].reversed() {
                guard let entry = row.entry else { continue }
                if entry.time < low { break }
                if entry.time <= high { keys.insert(entry.historyKey) }
            }
        }
        return keys
    }

    private static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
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

/// What `LogsRing.insertHistory` did.
nonisolated struct LogsHistoryMerge: Equatable {
    var inserted = 0
    var firstInsertedID: UInt64?
    /// Older matching records not inserted: the answer's count plus any past a top load's room.
    var leftOut: UInt64 = 0
    var markerFilled = false
    /// The marker was trimmed or cleared before the answer came; nothing changed.
    var anchorGone = false
}

nonisolated extension LogsRow {
    var entry: LogsEntry? {
        if case .record(let entry) = kind { return entry }
        return nil
    }
}
