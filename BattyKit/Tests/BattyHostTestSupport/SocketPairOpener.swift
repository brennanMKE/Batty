// SocketPairOpener.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
import Darwin
import Foundation
import HostProtocol
import Testing

/// Hands the client one end of a socket pair; the test plays the helper on
/// the other end.
nonisolated final class SocketPairOpener: HostChannelOpening, @unchecked Sendable {
    let helper: TestFrameClient
    private let clientFD: Int32

    init() {
        let (helper, fd) = TestFrameClient.pair()
        self.helper = helper
        self.clientFD = fd
    }

    private let once = HostOnce()

    /// Only once: a second open must never reuse a closed descriptor.
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        once.claim() ? completion(clientFD, nil) : completion(nil, "already opened")
    }
}
