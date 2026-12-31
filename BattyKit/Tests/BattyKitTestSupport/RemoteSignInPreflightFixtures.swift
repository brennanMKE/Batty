// RemoteSignInPreflightFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

enum RemoteSignInPreflightFixtures {
    static let details = GatewayServerDetails(serverVersion: "1.0", platform: nil, capabilities: nil, learnedAt: .distantPast, account: FakeOIDCServer.account)

    static let boundGordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [],
                                                 lastWorkingAddress: nil, shortName: "gordon", details: RemoteSignInPreflightFixtures.details)

    static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
}
