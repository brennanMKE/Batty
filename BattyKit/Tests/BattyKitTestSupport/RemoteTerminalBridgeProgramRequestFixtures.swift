// RemoteTerminalBridgeProgramRequestFixtures.swift

import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum RemoteTerminalBridgeProgramRequestFixtures {
    /// The frames of Belfry 0187.
    enum Frames {
        static func request(_ id: String, _ body: String = #"{"v":1,"id":"5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60","verb":"id"}"#, wait: Int? = 120) -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, body: body,
                                         requester: ClientRequester(pid: 4242, name: "claude", secret: .status), wait: wait))
        }

        static func proceed(_ id: String) -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, proceed: true))
        }

        static func cancelled(_ id: String, _ reason: ClientRequestCancelReason? = .callerGone) -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, cancelled: true, reason: reason))
        }
    }
}
