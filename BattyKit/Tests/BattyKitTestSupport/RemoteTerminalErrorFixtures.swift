// RemoteTerminalErrorFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum RemoteTerminalErrorFixtures {
    static let usage = GatewayRelayFixtures.usage
    static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)
}
