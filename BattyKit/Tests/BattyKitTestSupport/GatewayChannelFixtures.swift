// GatewayChannelFixtures.swift

@testable import BattyKit
@testable import BattyHostTerminals
import BattyGatewayCore
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os

nonisolated enum GatewaySocketPair {
    static func make() -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        SIGPIPESuppression.apply(to: fds[0])
        SIGPIPESuppression.apply(to: fds[1])
        return (fds[0], fds[1])
    }
}

/// Gives the client one end of a socket pair once; the other end goes to a
/// real `GatewayService` or a raw test peer.
nonisolated final class GatewaySocketPairOpener: GatewayChannelOpening, @unchecked Sendable {
    let peerFD: Int32
    private let clientFD: Int32
    private let once = HostOnce()

    init() {
        (peerFD, clientFD) = GatewaySocketPair.make()
    }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        once.claim() ? completion(clientFD, nil) : completion(nil, "already opened")
    }
}

nonisolated struct FailingGatewayOpener: GatewayChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no gateway")
    }
}

nonisolated enum GatewayChannelFixtures {
    static let readyKey = GatewayKeyStatus.ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: "abc"))
}
