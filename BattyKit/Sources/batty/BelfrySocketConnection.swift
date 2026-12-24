// BelfrySocketConnection.swift

import BattyXPCCore
import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BelfrySocketConnection")

nonisolated enum BelfryReceived: Equatable, Sendable {
    case bytes(Data)
    /// The other side finished in good order.
    case end
    case timedOut
    case failed
}

/// One connection to Belfry's local tier. It has no half-close: Belfry takes the end of the
/// caller's stream as the caller going away, and withdraws the request.
nonisolated protocol BelfryConnection {
    /// Returns how many bytes were written: fewer than all when the connection broke or the time ran out.
    func send(_ data: Data, until deadline: ContinuousClock.Instant) -> Int
    /// Waits for the next bytes, or for the end.
    func receive(until deadline: ContinuousClock.Instant) -> BelfryReceived
    func close()
}

/// The real one, over Belfry's Unix socket. It opens only a socket in a folder that this user owns
/// and no one else can write to, served by a process of this user: the caller sends a secret.
/// `BelfryLocalStatus` in BattyKit, which `batty` can't link, has the same checks; keep them in step.
nonisolated final class BelfrySocketConnection: BelfryConnection {
    enum Failure: Error, Equatable {
        case folder
        case connect(Int32)
        case peer
    }

    private var descriptor: Int32?

    /// `expectedPeerUID` is the uid the serving process must run as.
    init(path: String, expectedPeerUID: uid_t = getuid()) throws(Failure) {
        try Self.checkFolder(of: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .connect(errno) }
        do throws(Failure) {
            try Self.connect(fd, to: path, expectedPeerUID: expectedPeerUID)
        } catch {
            Darwin.close(fd)
            throw error
        }
        descriptor = fd
    }

    deinit { close() }

    /// Logs why when there is no Belfry to trust at `path`.
    static func open(path: String) -> Result<any BelfryConnection, Failure> {
        do throws(Failure) {
            return .success(try BelfrySocketConnection(path: path))
        } catch {
            logger.notice("no connection to Belfry: \(String(describing: error), privacy: .public)")
            return .failure(error)
        }
    }

    private static func checkFolder(of path: String) throws(Failure) {
        let folder = (path as NSString).deletingLastPathComponent
        var info = stat()
        guard stat(folder.isEmpty ? "." : folder, &info) == 0 else { throw .connect(errno) }
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { throw .folder }
    }

    private static func connect(_ fd: Int32, to path: String, expectedPeerUID: uid_t) throws(Failure) {
        var noSigPipe: Int32 = 1
        // A child that inherited the descriptor would keep the request open after this process ends.
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
        else { throw .connect(errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .connect(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw .connect(errno) }

        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == expectedPeerUID else { throw .peer }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw .connect(errno) }
    }

    func send(_ data: Data, until deadline: ContinuousClock.Instant) -> Int {
        guard let fd = descriptor else { return 0 }
        var sent = 0
        while sent < data.count {
            guard Self.wait(fd, for: POLLOUT, until: deadline) == .ready else { break }
            let count = data.withUnsafeBytes { write(fd, $0.baseAddress! + sent, data.count - sent) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            sent += count
        }
        return sent
    }

    func receive(until deadline: ContinuousClock.Instant) -> BelfryReceived {
        guard let fd = descriptor else { return .failed }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            switch Self.wait(fd, for: POLLIN, until: deadline) {
            case .timedOut: return .timedOut
            case .failed: return .failed
            case .ready: break
            }
            let count = read(fd, &chunk, chunk.count)
            if count > 0 { return .bytes(Data(chunk[0..<count])) }
            if count == 0 { return .end }
            if errno != EINTR, errno != EAGAIN { return .failed }
        }
    }

    func close() {
        guard let fd = descriptor else { return }
        descriptor = nil
        Darwin.close(fd)
    }

    private enum Readiness {
        case ready, timedOut, failed
    }

    private static func wait(_ fd: Int32, for events: Int32, until deadline: ContinuousClock.Instant) -> Readiness {
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { return .timedOut }
            var item = pollfd(fd: fd, events: Int16(events), revents: 0)
            let count = poll(&item, 1, Int32(clamping: Int((left / .milliseconds(1)).rounded(.up))))
            if count > 0 { return .ready }
            if count < 0, errno != EINTR { return .failed }
        }
    }
}
