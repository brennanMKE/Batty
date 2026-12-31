// ReservedLoopbackPort.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyServe

/// A TCP port on 127.0.0.1 for a test that frees a port and binds it again.
/// It is below the kernel's ephemeral range (49152-65535), so no `bind(0)`
/// and no outgoing connection is ever handed it. Until `release()`, a UDP
/// socket on the same number keeps every other user of this type off it, in
/// this test run and in others on this Mac.
nonisolated final class ReservedLoopbackPort: Sendable {
    static let range: Range<UInt16> = 44_000..<48_000

    let port: UInt16
    private let descriptor: Int32

    private init?(port: UInt16) {
        guard let descriptor = LoopbackBind.socket(type: SOCK_DGRAM) else { return nil }
        guard LoopbackBind.bind(descriptor, port: port) == 0 else {
            close(descriptor)
            return nil
        }
        self.port = port
        self.descriptor = descriptor
    }

    func release() { close(descriptor) }

    /// Reserves a port on which `start` succeeds, for a `start` that doesn't
    /// suspend.
    static func reserve(binding start: (UInt16) -> Bool) throws -> ReservedLoopbackPort {
        for candidate in candidates {
            guard let reservation = ReservedLoopbackPort(port: candidate) else { continue }
            if start(candidate) { return reservation }
            reservation.release()
        }
        throw StaticServerError.bindFailed("no free port in \(range)")
    }

    private static var candidates: [UInt16] {
        (0..<48).map { range.lowerBound + UInt16((Int(getpid()) + $0 * 97) % range.count) }
    }

    /// Reserves a port on which `start` succeeds. Only `.portInUse` moves on
    /// to another port, so call this for the first bind only: a rebind that
    /// finds the port in use is what these tests must report.
    static func reserve(starting start: @Sendable (UInt16) async throws -> UInt16) async throws -> ReservedLoopbackPort {
        for candidate in candidates {
            guard let reservation = ReservedLoopbackPort(port: candidate) else { continue }
            do {
                #expect(try await start(candidate) == candidate)
                return reservation
            } catch StaticServerError.portInUse {
                reservation.release()
            } catch {
                reservation.release()
                throw error
            }
        }
        throw StaticServerError.bindFailed("no free port among 48 in \(range)")
    }
}

/// A port with no listener and no open socket, on which a connection has just
/// closed with the listening side first (TIME_WAIT).
nonisolated struct RememberedLoopbackPort {
    let reservation: ReservedLoopbackPort

    init() throws {
        var listener: Int32 = -1
        reservation = try ReservedLoopbackPort.reserve { port in
            guard let descriptor = LoopbackBind.socket(type: SOCK_STREAM) else { return false }
            guard LoopbackBind.bind(descriptor, port: port) == 0, listen(descriptor, 1) == 0 else {
                close(descriptor)
                return false
            }
            listener = descriptor
            return true
        }
        let client = try #require(LoopbackBind.socket(type: SOCK_STREAM))
        try #require(LoopbackBind.connect(client, port: reservation.port) == 0)
        let accepted = accept(listener, nil, nil)
        try #require(accepted >= 0)
        _ = fcntl(accepted, F_SETFD, FD_CLOEXEC | FD_CLOFORK)
        var byte: UInt8 = 0
        // Each read returns 0 once the other side's FIN has arrived.
        shutdown(accepted, SHUT_WR)
        #expect(read(client, &byte, 1) == 0)
        close(client)
        #expect(read(accepted, &byte, 1) == 0)
        close(accepted)
        close(listener)
    }
}

nonisolated enum LoopbackBind {
    static func socket(type: Int32) -> Int32? {
        let descriptor = Darwin.socket(AF_INET, type, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC | FD_CLOFORK)
        return descriptor
    }

    /// 0, or the `errno` that `bind` to 127.0.0.1:`port` failed with.
    static func bind(_ descriptor: Int32, port: UInt16) -> Int32 {
        withLoopbackAddress(port) { Darwin.bind(descriptor, $0, $1) }
    }

    static func connect(_ descriptor: Int32, port: UInt16) -> Int32 {
        withLoopbackAddress(port) { Darwin.connect(descriptor, $0, $1) }
    }

    /// Closes at once, as a program that ends or a browser that gives up does,
    /// so the other side sees a reset.
    static func reset(_ descriptor: Int32) {
        var option = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        close(descriptor)
    }

    private static func withLoopbackAddress(_ port: UInt16, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return result == 0 ? 0 : errno
    }
}
