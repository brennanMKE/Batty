// GatewaySocketWriterTests.swift

@testable import BattyKitTestSupport
import Darwin
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewaySocketWriterTests {
    private final class Harness: @unchecked Sendable {
        let queue = DispatchQueue(label: "GatewaySocketWriterTests")
        let writerFD: Int32
        let readerFD: Int32
        let failures = AsyncMailbox<Int>()
        private var failureCount = 0
        var writer: GatewaySocketWriter!

        init(limit: Int = 2 * Int(GatewayFrame.maxFrameLength)) {
            (writerFD, readerFD) = GatewaySocketPair.make()
            _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
            queue.sync {
                writer = GatewaySocketWriter(fd: writerFD, queue: queue, limit: limit) { [self] in
                    failureCount += 1
                    failures.put(failureCount)
                }
            }
        }

        func enqueue(_ data: Data) {
            queue.async { self.writer.enqueue(data) }
        }

        func finish() {
            queue.sync { writer.cancel() }
            close(writerFD)
            close(readerFD)
        }
    }

    @Test func deliversEverythingAcrossAFullSocket() async throws {
        let harness = Harness()
        let payload = Data((0..<(4 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        harness.enqueue(payload)
        let readerFD = harness.readerFD
        let received = await Task.detached { () -> Data in
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while data.count < payload.count {
                let count = buffer.withUnsafeMutableBytes { read(readerFD, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                data.append(contentsOf: buffer[0..<count])
            }
            return data
        }.value
        #expect(received == payload)
        harness.queue.sync {}
        #expect(harness.failures.buffered.isEmpty)
        harness.finish()
    }

    @Test func exceedingTheLimitFailsOnce() async {
        let harness = Harness(limit: 512 * 1024)
        // The peer never reads: the socket fills, then the pending bytes pass the limit.
        for _ in 0..<16 { harness.enqueue(Data(repeating: 7, count: 128 * 1024)) }
        #expect(await harness.failures.next() == 1)
        harness.enqueue(Data(repeating: 7, count: 1024 * 1024))
        harness.queue.sync {}
        #expect(harness.failures.buffered.isEmpty)
        harness.finish()
    }

    @Test func peerClosedFails() async {
        let harness = Harness()
        close(harness.readerFD)
        harness.enqueue(Data(repeating: 1, count: 1024))
        #expect(await harness.failures.next() == 1)
        harness.queue.sync { harness.writer.cancel() }
        close(harness.writerFD)
    }
}

nonisolated struct GatewaySocketWriterWaterMarkTests {
    @Test func belowLowWaterFiresAfterHighWater() async {
        let queue = DispatchQueue(label: "GatewaySocketWriterWaterMarkTests")
        let (writerFD, readerFD) = GatewaySocketPair.make()
        _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
        let drained = AsyncMailbox<Bool>()
        nonisolated(unsafe) var writer: GatewaySocketWriter!
        let above = queue.sync { () -> Bool in
            writer = GatewaySocketWriter(fd: writerFD, queue: queue, highWater: 256 * 1024, lowWater: 64 * 1024) {}
            writer.onBelowLowWater = { drained.put(true) }
            writer.enqueue(Data(repeating: 3, count: 1024 * 1024))
            return writer.isAboveHighWater
        }
        #expect(above)
        #expect(drained.buffered.isEmpty)
        let total = await Task.detached { () -> Int in
            var total = 0
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while total < 1024 * 1024 {
                let count = buffer.withUnsafeMutableBytes { read(readerFD, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                total += count
            }
            return total
        }.value
        #expect(total == 1024 * 1024)
        #expect(await drained.next() == true)
        queue.sync { writer.cancel() }
        close(writerFD)
        close(readerFD)
    }

    @Test(arguments: [false, true])
    func cancelReportsCancelledWithAndWithoutASource(fillFirst: Bool) async {
        let queue = DispatchQueue(label: "GatewaySocketWriterWaterMarkTests.cancel")
        let (writerFD, readerFD) = GatewaySocketPair.make()
        _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
        let cancelled = AsyncMailbox<Bool>()
        queue.sync {
            let writer = GatewaySocketWriter(fd: writerFD, queue: queue, onCancelled: { cancelled.put(true) }) {}
            // A peer that never reads makes the writer wait on a write source.
            if fillFirst { writer.enqueue(Data(repeating: 1, count: 2 * 1024 * 1024)) }
            writer.cancel()
            writer.cancel()
        }
        #expect(await cancelled.next() == true)
        queue.sync {}
        #expect(cancelled.buffered.isEmpty)
        close(writerFD)
        close(readerFD)
    }

    @Test func notifyWhenPendingRunsAtOnceWhenAlreadyBelow() {
        let queue = DispatchQueue(label: "GatewaySocketWriterWaterMarkTests.room")
        let (writerFD, readerFD) = GatewaySocketPair.make()
        _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
        let ran = queue.sync { () -> Int in
            let writer = GatewaySocketWriter(fd: writerFD, queue: queue) {}
            var ran = 0
            writer.notifyWhenPending(atMost: 0) { ran += 1 }
            writer.cancel()
            return ran
        }
        #expect(ran == 1)
        close(writerFD)
        close(readerFD)
    }

    @Test func notifyWhenPendingRunsOnceTheQueueDrains() async {
        let queue = DispatchQueue(label: "GatewaySocketWriterWaterMarkTests.drain")
        let (writerFD, readerFD) = GatewaySocketPair.make()
        _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
        let room = AsyncMailbox<Int>()
        nonisolated(unsafe) var writer: GatewaySocketWriter!
        let pendingAtRegistration = queue.sync { () -> Int in
            writer = GatewaySocketWriter(fd: writerFD, queue: queue) {}
            writer.enqueue(Data(repeating: 5, count: 1024 * 1024))
            writer.notifyWhenPending(atMost: 64 * 1024) { room.put(writer.pendingCount) }
            writer.notifyWhenPending(atMost: 0) { room.put(-1) }
            return writer.pendingCount
        }
        #expect(pendingAtRegistration > 64 * 1024)
        #expect(room.buffered.isEmpty)
        let total = await Task.detached { () -> Int in
            var total = 0
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while total < 1024 * 1024 {
                let count = buffer.withUnsafeMutableBytes { read(readerFD, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                total += count
            }
            return total
        }.value
        #expect(total == 1024 * 1024)
        let first = await room.next()
        #expect(first.map { $0 >= 0 && $0 <= 64 * 1024 } == true)
        #expect(await room.next() == -1)
        queue.sync { writer.cancel() }
        #expect(room.buffered.isEmpty)
        close(writerFD)
        close(readerFD)
    }

    @Test func cancelDropsPendingRoomWaiters() {
        let queue = DispatchQueue(label: "GatewaySocketWriterWaterMarkTests.cancelRoom")
        let (writerFD, readerFD) = GatewaySocketPair.make()
        _ = fcntl(writerFD, F_SETFL, fcntl(writerFD, F_GETFL) | O_NONBLOCK)
        let ran = queue.sync { () -> Int in
            let writer = GatewaySocketWriter(fd: writerFD, queue: queue) {}
            writer.enqueue(Data(repeating: 5, count: 1024 * 1024))
            var ran = 0
            writer.notifyWhenPending(atMost: 0) { ran += 1 }
            writer.cancel()
            writer.notifyWhenPending(atMost: .max) { ran += 1 }
            return ran
        }
        #expect(ran == 0)
        close(writerFD)
        close(readerFD)
    }
}
