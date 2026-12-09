// GatewaySocketWriterTests.swift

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
