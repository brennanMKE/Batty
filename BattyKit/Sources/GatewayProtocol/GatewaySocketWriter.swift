// GatewaySocketWriter.swift

import Darwin
import Dispatch
import Foundation

/// Buffers writes to a non-blocking socket: what the socket doesn't take now
/// is written when it becomes writable. Use it only on `queue`.
///
/// It doesn't own the descriptor. The owner closes it only once `onCancelled`
/// has run and its own read source has finished cancelling: libdispatch needs
/// every source on a descriptor cancelled before the descriptor closes.
///
/// `highWater`/`lowWater` let a producer pause: past `highWater` it waits for
/// `onBelowLowWater`, which runs once the queue has drained to `lowWater`.
public nonisolated final class GatewaySocketWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let limit: Int
    private let onFailure: () -> Void
    private let onCancelled: (() -> Void)?
    public let highWater: Int
    public let lowWater: Int
    /// Runs on `queue` when the pending bytes fall to `lowWater` after having
    /// passed `highWater`.
    public var onBelowLowWater: (() -> Void)?
    private var wasAboveHighWater = false
    private var cancelReported = false
    private var pending = Data()
    private var offset = 0
    private var source: DispatchSourceWrite?
    private var sourceRunning = false
    private var finished = false
    private var roomWaiters: [(bytes: Int, body: () -> Void)] = []

    /// `limit` bounds the bytes waiting to be written; past it the peer isn't
    /// reading and the writer fails.
    /// `onCancelled` runs once, on `queue`, when the writer will never touch
    /// `fd` again after `cancel()`.
    public init(
        fd: Int32,
        queue: DispatchQueue,
        limit: Int = 2 * Int(GatewayFrame.maxFrameLength),
        highWater: Int = 4 * 1024 * 1024,
        lowWater: Int = 1024 * 1024,
        onCancelled: (() -> Void)? = nil,
        onFailure: @escaping () -> Void
    ) {
        self.fd = fd
        self.queue = queue
        self.limit = limit
        self.highWater = highWater
        self.lowWater = min(lowWater, highWater)
        self.onCancelled = onCancelled
        self.onFailure = onFailure
    }

    deinit {
        // A suspended source must be resumed before it is released.
        if let source {
            source.cancel()
            if !sourceRunning { source.resume() }
        }
    }

    public var pendingCount: Int { pending.count - offset }

    public var isAboveHighWater: Bool { pendingCount > highWater }

    public func enqueue(_ data: Data) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finished, !data.isEmpty else { return }
        if offset > 0, offset >= pending.count / 2 {
            pending = Data(pending[(pending.startIndex + offset)...])
            offset = 0
        }
        pending.append(data)
        guard pendingCount <= limit else {
            fail()
            return
        }
        if isAboveHighWater { wasAboveHighWater = true }
        if !sourceRunning { drain() }
    }

    /// Runs `body` once, on `queue`: now if at most `bytes` are pending, else
    /// the first time the pending bytes fall to `bytes`. Waiters run in the
    /// order they were added; `cancel()` drops them without running them.
    public func notifyWhenPending(atMost bytes: Int, _ body: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finished else { return }
        if pendingCount <= bytes {
            body()
        } else {
            roomWaiters.append((bytes, body))
        }
    }

    public func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        finished = true
        roomWaiters.removeAll()
        pending = Data()
        offset = 0
        wasAboveHighWater = false
        let report = !cancelReported
        cancelReported = true
        if let source {
            // Its cancel handler reports, even if this writer is gone by then.
            source.cancel()
            // A suspended source must be resumed before it is released.
            if !sourceRunning { source.resume() }
            self.source = nil
        } else if report {
            onCancelled?()
        }
        sourceRunning = false
    }

    private func noteDrained() {
        if wasAboveHighWater, pendingCount <= lowWater {
            wasAboveHighWater = false
            onBelowLowWater?()
        }
        runRoomWaiters()
    }

    private func runRoomWaiters() {
        guard !finished, !roomWaiters.isEmpty else { return }
        let pending = pendingCount
        let ready = roomWaiters.filter { pending <= $0.bytes }
        guard !ready.isEmpty else { return }
        roomWaiters.removeAll { pending <= $0.bytes }
        ready.forEach { $0.body() }
    }

    private func drain() {
        while !finished, pendingCount > 0 {
            let written = pending.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                waitUntilWritable()
                noteDrained()
                return
            } else {
                fail()
                return
            }
        }
        guard !finished else { return }
        pending = Data()
        offset = 0
        if sourceRunning, let source {
            source.suspend()
            sourceRunning = false
        }
        noteDrained()
    }

    private func waitUntilWritable() {
        guard !sourceRunning else { return }
        if source == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            source.setCancelHandler { [onCancelled] in onCancelled?() }
            self.source = source
        }
        sourceRunning = true
        source?.resume()
    }

    private func fail() {
        guard !finished else { return }
        cancel()
        onFailure()
    }
}

/// Closes a descriptor once every holder has released it.
public nonisolated final class DescriptorCloser: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var holders: Int

    public init(fd: Int32, holders: Int) {
        self.fd = fd
        self.holders = holders
    }

    public func release() {
        let close = lock.withLock { () -> Bool in
            holders -= 1
            return holders == 0
        }
        if close { Darwin.close(fd) }
    }
}
