// GatewayDataOutboxTests.swift

import BattyGatewayCore
import Foundation
import GatewayProtocol
import Testing

/// A writer that holds what it is given until the test drains it.
private nonisolated final class FakeDataSink: GatewayDataSink {
    var written: [GatewayMessage] = []
    var pendingCount = 0
    private var waiters: [(Int, () -> Void)] = []
    var waiterCount: Int { waiters.count }

    func enqueue(_ data: Data) {
        pendingCount += data.count
        var decoder = GatewayFrameDecoder()
        for frame in (try? decoder.append(data)) ?? [] {
            if let message = try? GatewayMessage(frame: frame) { written.append(message) }
        }
    }

    func notifyWhenPending(atMost bytes: Int, _ body: @escaping () -> Void) {
        if pendingCount <= bytes { body() } else { waiters.append((bytes, body)) }
    }

    func drain() {
        pendingCount = 0
        let ready = waiters
        waiters.removeAll()
        ready.forEach { $0.1() }
    }

    var payloads: [GatewayDataPayload] {
        written.compactMap { if case .dataPayload(let payload) = $0 { payload } else { nil } }
    }
}

nonisolated struct GatewayDataOutboxTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func batch(_ records: Int, dropped: Int = 0) -> Data {
        json("{\"dropped\":\(dropped),\"records\":[\((0..<records).map { "{\"m\":\"\($0)\"}" }.joined(separator: ","))]}")
    }

    @Test func stateSlotKeepsOnlyTheNewest() {
        let sink = FakeDataSink()
        sink.pendingCount = 100
        let outbox = GatewayDataOutbox(sink: sink, budget: 10)
        for seq in 1...5 { outbox.put(subscriptionID: 1, kind: .snapshot, seq: UInt64(seq), json: json("{\"n\":\(seq)}")) }
        #expect(sink.payloads.isEmpty)
        #expect(outbox.superseded == 4)
        sink.drain()
        #expect(sink.payloads.map(\.seq) == [5])
        #expect(sink.payloads.first?.json == json("{\"n\":5}"))
    }

    @Test func eventsQueueDropsTheOldestAndCountsItsRecords() {
        let sink = FakeDataSink()
        sink.pendingCount = 100
        let outbox = GatewayDataOutbox(sink: sink, budget: 10, maxEventBatches: 2)
        outbox.put(subscriptionID: 1, kind: .events, seq: 1, json: batch(3, dropped: 2))
        outbox.put(subscriptionID: 1, kind: .events, seq: 2, json: batch(1))
        outbox.put(subscriptionID: 1, kind: .events, seq: 3, json: batch(4))
        sink.drain()
        #expect(sink.payloads.map(\.seq) == [2])
        #expect(sink.payloads.first?.droppedHere == 5)
    }

    @Test func droppedCountRidesOnTheNextDeliveredBatchThenResets() {
        let sink = FakeDataSink()
        sink.pendingCount = 2_000_000
        let outbox = GatewayDataOutbox(sink: sink, budget: 1_000_000, maxEventBatches: 1)
        outbox.put(subscriptionID: 1, kind: .events, seq: 1, json: batch(2))
        outbox.put(subscriptionID: 1, kind: .events, seq: 2, json: batch(1))
        // The waiting batch goes out with the count, the next ones without.
        sink.drain()
        outbox.put(subscriptionID: 1, kind: .events, seq: 3, json: batch(1))
        outbox.put(subscriptionID: 1, kind: .events, seq: 4, json: batch(1))
        #expect(sink.payloads.map(\.seq) == [2, 3, 4])
        #expect(sink.payloads.map(\.droppedHere) == [2, 0, 0])
    }

    @Test func nothingIsWrittenWhileTheSinkIsOverBudget() {
        let sink = FakeDataSink()
        sink.pendingCount = 11
        let outbox = GatewayDataOutbox(sink: sink, budget: 10)
        outbox.put(subscriptionID: 1, kind: .snapshot, seq: 1, json: json("{}"))
        outbox.put(subscriptionID: 2, kind: .events, seq: 1, json: batch(1))
        #expect(sink.written.isEmpty)
        #expect(sink.waiterCount == 1)
        #expect(outbox.hasPending)
    }

    @Test func flushResumesWhenTheSinkDrains() {
        let sink = FakeDataSink()
        let outbox = GatewayDataOutbox(sink: sink, budget: 10)
        // Under budget: the first goes out; the writer is then over budget.
        outbox.put(subscriptionID: 1, kind: .snapshot, seq: 1, json: json("{\"n\":1}"))
        outbox.put(subscriptionID: 1, kind: .snapshot, seq: 2, json: json("{\"n\":2}"))
        #expect(sink.payloads.map(\.seq) == [1])
        sink.drain()
        #expect(sink.payloads.map(\.seq) == [1, 2])
        #expect(!outbox.hasPending)
        #expect(sink.waiterCount == 0)
    }

    @Test func removeDropsAPendingPayload() {
        let sink = FakeDataSink()
        sink.pendingCount = 100
        let outbox = GatewayDataOutbox(sink: sink, budget: 10)
        outbox.put(subscriptionID: 1, kind: .snapshot, seq: 1, json: json("{}"))
        outbox.put(subscriptionID: 2, kind: .snapshot, seq: 1, json: json("{}"))
        outbox.remove(1)
        outbox.end(GatewayDataEnded(subscriptionID: 2, reason: .ended(.init(reason: .targetEnded))))
        sink.drain()
        #expect(sink.payloads.isEmpty)
        #expect(sink.written == [.dataEnded(GatewayDataEnded(subscriptionID: 2, reason: .ended(.init(reason: .targetEnded))))])
    }

    @Test func subscriptionsAreServedRoundRobin() {
        let sink = FakeDataSink()
        sink.pendingCount = 2_000_000
        let outbox = GatewayDataOutbox(sink: sink, budget: 1_000_000)
        for seq in 1...3 { outbox.put(subscriptionID: 1, kind: .events, seq: UInt64(seq), json: batch(1)) }
        for seq in 1...2 { outbox.put(subscriptionID: 2, kind: .events, seq: UInt64(seq), json: batch(1)) }
        outbox.put(subscriptionID: 3, kind: .snapshot, seq: 1, json: json("{}"))
        outbox.put(subscriptionID: 3, kind: .snapshot, seq: 2, json: json("{}"))
        sink.drain()
        #expect(sink.payloads.map { "\($0.subscriptionID).\($0.seq)" } == ["1.1", "2.1", "3.2", "1.2", "2.2", "1.3"])
    }
}
