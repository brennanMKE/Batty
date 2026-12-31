// RemoteTerminalBridgeLinkRequestFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum RemoteTerminalBridgeLinkRequestFixtures {
    static func replies(_ handle: FakeRemoteHandle) -> [ClientRequestReply] {
        handle.sent.buffered.compactMap { if case .clientReply(let reply) = $0 { reply } else { nil } }
    }
}
