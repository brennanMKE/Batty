// ReservedLoopbackPort.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit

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

    /// Reserves a port on which `start` succeeds. Only `.portInUse` moves on
    /// to another port, so call this for the first bind only: a rebind that
    /// finds the port in use is what these tests must report.
    static func reserve(starting start: @Sendable (UInt16) async throws -> UInt16) async throws -> ReservedLoopbackPort {
        let span = Int(range.count)
        for attempt in 0..<48 {
            let candidate = range.lowerBound + UInt16((Int(getpid()) + attempt * 97) % span)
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

nonisolated enum LoopbackBind {
    static func socket(type: Int32) -> Int32? {
        let descriptor = Darwin.socket(AF_INET, type, 0)
        return descriptor >= 0 ? descriptor : nil
    }

    /// 0, or the `errno` that `bind` to 127.0.0.1:`port` failed with.
    static func bind(_ descriptor: Int32, port: UInt16) -> Int32 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return result == 0 ? 0 : errno
    }
}
