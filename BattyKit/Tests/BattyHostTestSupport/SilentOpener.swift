// SilentOpener.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Darwin
import Foundation
import HostProtocol
import Testing

/// Answers no open by itself. The test answers each one, or lets it time out.
nonisolated final class SilentOpener: HostChannelOpening, @unchecked Sendable {
    struct Open: Sendable {
        let cancellation: ChannelOpenCancellation
        let complete: @Sendable (Int32?, HostChannelOpenFailure?) -> Void

        /// Hands over a socket and returns the helper's end.
        func connect() -> TestFrameClient {
            let (helper, fd) = TestFrameClient.pair()
            complete(fd, nil)
            return helper
        }

        func fail(_ reason: String = "no helper") {
            complete(nil, HostChannelOpenFailure(reason: reason))
        }

        func reject(peer: pid_t) {
            complete(nil, HostChannelOpenFailure(reason: "rejected", peerPID: peer, rejected: true))
        }
    }

    let opens = AsyncMailbox<Open>()
    private let lock = NSLock()
    private var count = 0

    var openCount: Int { lock.withLock { count } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        openReportingPeer(cancellation: ChannelOpenCancellation()) { completion($0, $1?.reason) }
    }

    func openReportingPeer(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        lock.withLock { count += 1 }
        opens.put(Open(cancellation: cancellation, complete: completion))
    }
}
