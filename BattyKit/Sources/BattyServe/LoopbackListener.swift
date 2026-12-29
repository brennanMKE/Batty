// LoopbackListener.swift

import Darwin
import Foundation

/// The sockets under `StaticFileServer`: plain ones, because `NWListener`
/// refuses every port in the kernel's port table, also those that a virtual
/// machine's network address translation or a closed connection still has
/// there, with no program listening. `bind` doesn't.
public nonisolated enum LoopbackListener {
    /// A non-blocking socket that listens on `127.0.0.1:requested`, or on a
    /// free port when nil. May wait up to a second for a listener that
    /// doesn't answer, so not for the main actor.
    static func open(
        port requested: UInt16?, isAnswering: (UInt16) -> Bool = isAnswering(on:)
    ) throws(StaticServerError) -> (descriptor: Int32, port: UInt16) {
        if let requested, isAnswering(requested) { throw .portInUse(Int(requested)) }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure(errno, port: requested) }
        prepare(descriptor)
        if requested != nil {
            // Binds despite connections that are still closing. It would also
            // bind beside a listener on every address, hence `isAnswering`.
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        let bound = withAddress(port: requested ?? 0) { bind(descriptor, $0, $1) }
        guard bound == 0, listen(descriptor, SOMAXCONN) == 0, let port = localPort(of: descriptor) else {
            let code = errno
            close(descriptor)
            throw failure(code, port: requested)
        }
        return (descriptor, port)
    }

    enum Accepted: Equatable {
        case connection(Int32)
        case none
        /// `accept` failed with this `errno`, mostly for want of descriptors.
        /// The kernel drops the connection it was about to hand over; others
        /// may be queued, so the listener can still be readable.
        case failed(Int32)
    }

    static func acceptNext(_ listener: Int32) -> Accepted {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor >= 0 {
                prepare(descriptor)
                return .connection(descriptor)
            }
            switch errno {
            case EINTR, ECONNABORTED: continue
            case EAGAIN: return .none
            case let code: return .failed(code)
            }
        }
    }

    /// Whether something accepts connections on the port at 127.0.0.1 or
    /// `::1`, where a browser may look first for `localhost`. A listener
    /// that doesn't answer within a second counts.
    public static func isAnswering(on port: UInt16) -> Bool {
        accepts(AF_INET, port: port) || accepts(AF_INET6, port: port)
    }

    /// Only 127.0.0.1. A dev server that listens on `localhost` may have just `::1`.
    public static func isAnsweringOnIPv4(on port: UInt16) -> Bool { accepts(AF_INET, port: port) }

    private static func accepts(_ family: Int32, port: UInt16) -> Bool {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        prepare(descriptor)
        let result = family == AF_INET
            ? withAddress(port: port) { connect(descriptor, $0, $1) }
            : withIPv6Address(port: port) { connect(descriptor, $0, $1) }
        if result != 0 {
            guard errno == EINPROGRESS else { return false }
            var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            var ready = poll(&poller, 1, 1000)
            while ready < 0, errno == EINTR { ready = poll(&poller, 1, 1000) }
            guard ready == 1 else { return true }
            var code: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &length)
            // A listener whose queue is full resets the connection; a port
            // without one refuses it.
            if code == ECONNRESET || code == ETIMEDOUT { return true }
            guard code == 0 else { return false }
        }
        // A free port in the ephemeral range can be handed to this very
        // socket, which then connects to itself.
        return localPort(of: descriptor) != port
    }

    /// Children must not inherit the sockets: one that did would keep the
    /// port, or a browser's connection, open after the server has stopped.
    /// `FD_CLOFORK` comes second and on its own, so that a macOS version
    /// without it still sets `FD_CLOEXEC`.
    ///
    /// `SO_NOSIGPIPE` on the listener is what protects the connections, which
    /// inherit it: without that, setting it on one that the browser has already
    /// reset fails, though its request can still be read, and the answer would
    /// end Batty.
    private static func prepare(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC | FD_CLOFORK)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func failure(_ code: Int32, port: UInt16?) -> StaticServerError {
        if code == EADDRINUSE { return .portInUse(Int(port ?? 0)) }
        return .bindFailed(String(cString: strerror(code)))
    }

    private static func localPort(of descriptor: Int32) -> UInt16? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &storage) { pointer -> UInt16? in
            let result = pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
            guard result == 0 else { return nil }
            // The port is at the same offset in `sockaddr_in` and `sockaddr_in6`.
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
    }

    private static func withAddress(port: UInt16, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, length) }
        }
    }

    private static func withIPv6Address(port: UInt16, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in6()
        let length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        address.sin6_len = UInt8(length)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, length) }
        }
    }
}
