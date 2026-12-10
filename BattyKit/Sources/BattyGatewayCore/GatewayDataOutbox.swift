// GatewayDataOutbox.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayDataOutbox")

/// Where an outbox writes: an app client's `GatewaySocketWriter`, or a fake in
/// tests. Used only on the owner's queue.
public nonisolated protocol GatewayDataSink: AnyObject {
    var pendingCount: Int { get }
    func enqueue(_ data: Data)
    func notifyWhenPending(atMost bytes: Int, _ body: @escaping () -> Void)
}

nonisolated extension GatewaySocketWriter: GatewayDataSink {}

/// One app client's data payloads on their way to its socket. Terminals and
/// data share the socket's writer, so data enters it only while it holds at
/// most `budget` bytes, one payload at a time, round-robin across
/// subscriptions. What can't go out waits here: one snapshot per subscription,
/// newest wins, and at most `maxEventBatches` log batches, dropping the oldest
/// and counting its records. Confined to the owner's queue.
public nonisolated final class GatewayDataOutbox: @unchecked Sendable {
    private struct Entry {
        var snapshot: (seq: UInt64, json: Data)?
        var events: [(seq: UInt64, json: Data)] = []
        var droppedHere: UInt64 = 0

        var isEmpty: Bool { snapshot == nil && events.isEmpty }
    }

    private let sink: any GatewayDataSink
    private let budget: Int
    private let maxEventBatches: Int
    private var entries: [UInt64: Entry] = [:]
    /// Subscriptions with something to send, in round-robin order.
    private var order: [UInt64] = []
    private var waitingForRoom = false
    private var cancelled = false
    /// Snapshots replaced before they were sent.
    public private(set) var superseded = 0

    public init(sink: any GatewayDataSink, budget: Int = 256 * 1024, maxEventBatches: Int = 64) {
        self.sink = sink
        self.budget = budget
        self.maxEventBatches = max(maxEventBatches, 1)
    }

    /// Queues one payload for `subscriptionID` and sends what the writer has
    /// room for.
    public func put(subscriptionID: UInt64, kind: GatewayDataPayload.Kind, seq: UInt64, json: Data) {
        guard !cancelled else { return }
        var entry = entries[subscriptionID] ?? Entry()
        switch kind {
        case .snapshot:
            if entry.snapshot != nil {
                superseded += 1
                logger.debug("subscription \(subscriptionID, privacy: .public): an unsent snapshot was replaced")
            }
            entry.snapshot = (seq, json)
        case .events:
            entry.events.append((seq, json))
            if entry.events.count > maxEventBatches {
                let oldest = entry.events.removeFirst()
                let lost = Self.recordCount(oldest.json)
                entry.droppedHere += lost
                logger.debug("subscription \(subscriptionID, privacy: .public): dropped a log batch of \(lost, privacy: .public) records")
            }
        }
        entries[subscriptionID] = entry
        if !order.contains(subscriptionID) { order.append(subscriptionID) }
        flush()
    }

    /// Drops what waits for `subscriptionID`: on pause, close and end.
    public func remove(_ subscriptionID: UInt64) {
        entries[subscriptionID] = nil
        order.removeAll { $0 == subscriptionID }
    }

    /// Writes a small control message (`dataOpened`, `dataInterrupted`) at once.
    public func send(_ message: GatewayMessage) {
        guard !cancelled else { return }
        sink.enqueue(message.encoded())
    }

    /// Drops what waits, then writes `dataEnded`, so no payload follows it.
    public func end(_ ended: GatewayDataEnded) {
        remove(ended.subscriptionID)
        send(.dataEnded(ended))
    }

    /// The client went away: nothing more is written.
    public func cancel() {
        cancelled = true
        entries.removeAll()
        order.removeAll()
    }

    public var hasPending: Bool { !order.isEmpty }

    private func flush() {
        guard !cancelled, !waitingForRoom else { return }
        while !order.isEmpty, sink.pendingCount <= budget {
            let id = order.removeFirst()
            guard var entry = entries[id] else { continue }
            let payload: GatewayDataPayload
            if let snapshot = entry.snapshot {
                entry.snapshot = nil
                payload = GatewayDataPayload(subscriptionID: id, kind: .snapshot, seq: snapshot.seq, json: snapshot.json)
            } else if !entry.events.isEmpty {
                let batch = entry.events.removeFirst()
                payload = GatewayDataPayload(subscriptionID: id, kind: .events, seq: batch.seq, droppedHere: entry.droppedHere, json: batch.json)
                entry.droppedHere = 0
            } else {
                entries[id] = nil
                continue
            }
            if entry.isEmpty {
                entries[id] = nil
            } else {
                entries[id] = entry
                order.append(id)
            }
            sink.enqueue(GatewayMessage.dataPayload(payload).encoded())
        }
        guard !order.isEmpty, !cancelled else { return }
        waitingForRoom = true
        sink.notifyWhenPending(atMost: budget) { [weak self] in
            guard let self else { return }
            waitingForRoom = false
            flush()
        }
    }

    /// The records in a dropped batch, plus the server's own `dropped` count
    /// in it. Records are counted, never decoded.
    static func recordCount(_ json: Data) -> UInt64 {
        guard let count = try? JSONDecoder().decode(BatchCount.self, from: json) else { return 0 }
        return count.dropped + UInt64(count.records)
    }

    private struct BatchCount: Decodable {
        var dropped: UInt64
        var records: Int

        enum CodingKeys: String, CodingKey {
            case dropped, records
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            dropped = try container.decodeIfPresent(UInt64.self, forKey: .dropped) ?? 0
            let list = try container.nestedUnkeyedContainer(forKey: .records)
            records = list.count ?? 0
        }
    }
}
