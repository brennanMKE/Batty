// GatewaySocketWriter.swift

import Darwin
import Dispatch
import Foundation

/// Buffers writes to a non-blocking socket: what the socket doesn't take now
/// is written when it becomes writable. Use it only on `queue`.
///
/// It doesn't own the descriptor; the owner closes it after `cancel()`.
/// Backpressure to a Belfry stream is built on top of this, not here.
public nonisolated final class GatewaySocketWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let limit: Int
    private let onFailure: () -> Void
    private var pending = Data()
    private var offset = 0
    private var source: DispatchSourceWrite?
    private var sourceRunning = false
    private var finished = false

    /// `limit` bounds the bytes waiting to be written; past it the peer isn't
    /// reading and the writer fails.
    public init(fd: Int32, queue: DispatchQueue, limit: Int = 2 * Int(GatewayFrame.maxFrameLength), onFailure: @escaping () -> Void) {
        self.fd = fd
        self.queue = queue
        self.limit = limit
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
        if !sourceRunning { drain() }
    }

    public func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        finished = true
        pending = Data()
        offset = 0
        if let source {
            source.cancel()
            // A suspended source must be resumed before it is released.
            if !sourceRunning { source.resume() }
            self.source = nil
        }
        sourceRunning = false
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
                return
            } else {
                fail()
                return
            }
        }
        pending = Data()
        offset = 0
        if sourceRunning, let source {
            source.suspend()
            sourceRunning = false
        }
    }

    private func waitUntilWritable() {
        guard !sourceRunning else { return }
        if source == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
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
