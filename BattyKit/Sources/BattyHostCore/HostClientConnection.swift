// HostClientConnection.swift

import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "HostClientConnection")

/// One client's end of a stream socket: frames in, a bounded queue of frames
/// out. Confined to the supervisor's queue.
nonisolated final class HostClientConnection: @unchecked Sendable {
    let fd: Int32
    let id = UUID()
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var decoder = HostFrameDecoder()
    private var outgoing: [Data] = []
    private var outgoingOffset = 0
    private(set) var pendingBytes = 0
    private var closeWhenFlushed = false
    private var drainArmed = false
    private(set) var isClosed = false
    var helloReceived = false
    var clientKind = ""

    var onMessage: ((HostClientConnection, HostMessage) -> Void)?
    var onClosed: ((HostClientConnection) -> Void)?
    /// Called when `pendingBytes` drops to the low-water mark or below.
    var onDrained: ((HostClientConnection) -> Void)?
    var lowWater = 256 * 1024

    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
    }

    func start() {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let fd = self.fd
        let closer = FDCloser(fd: fd, users: 2)
        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { [weak self] in self?.readAvailable() }
        read.setCancelHandler { closer.release() }
        readSource = read
        let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        write.setEventHandler { [weak self] in self?.flush() }
        write.setCancelHandler { closer.release() }
        writeSource = write
        read.resume()
    }

    deinit {
        // A dispatch source released while suspended or never resumed aborts
        // the process.
        releaseSources()
    }

    private func releaseSources() {
        if let writeSource {
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
            writeSource.cancel()
            self.writeSource = nil
        }
        readSource?.cancel()
        readSource = nil
    }

    func send(_ message: HostMessage) {
        guard !isClosed, !closeWhenFlushed else { return }
        let data = message.encoded()
        outgoing.append(data)
        pendingBytes += data.count
        if pendingBytes > lowWater { drainArmed = true }
        flush()
    }

    /// Sends what is queued, then closes.
    func closeAfterFlush() {
        guard !isClosed else { return }
        closeWhenFlushed = true
        flush()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        outgoing.removeAll()
        pendingBytes = 0
        releaseSources()
        onClosed?(self)
        onClosed = nil
        onMessage = nil
        onDrained = nil
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            logger.info("client \(self.id, privacy: .public) closed its end")
            close()
            return
        }
        let frames: [HostFrame]
        do {
            frames = try decoder.append(Data(buffer[0..<count]))
        } catch {
            logger.error("client \(self.id, privacy: .public) sent a bad frame: \(String(describing: error), privacy: .public)")
            close()
            return
        }
        for frame in frames {
            guard !isClosed else { return }
            do {
                onMessage?(self, try HostMessage(frame: frame))
            } catch {
                logger.error("client \(self.id, privacy: .public) sent a malformed \(String(describing: frame.type), privacy: .public)")
                send(.error(HostErrorReply(code: .malformed, message: "Malformed \(frame.type)")))
            }
        }
    }

    private func flush() {
        guard !isClosed else { return }
        defer { notifyIfDrained() }
        while let first = outgoing.first {
            let remaining = first.count - outgoingOffset
            let written = first.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: outgoingOffset), remaining) }
            if written > 0 {
                pendingBytes -= written
                if written == remaining {
                    outgoing.removeFirst()
                    outgoingOffset = 0
                } else {
                    outgoingOffset += written
                }
                continue
            }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN {
                if writeSourceSuspended {
                    writeSourceSuspended = false
                    writeSource?.resume()
                }
                return
            }
            logger.notice("client \(self.id, privacy: .public) write failed errno=\(errno, privacy: .public)")
            close()
            return
        }
        if !writeSourceSuspended {
            writeSourceSuspended = true
            writeSource?.suspend()
        }
        if closeWhenFlushed {
            close()
        }
    }

    private func notifyIfDrained() {
        guard drainArmed, !isClosed, pendingBytes <= lowWater else { return }
        drainArmed = false
        onDrained?(self)
    }
}
