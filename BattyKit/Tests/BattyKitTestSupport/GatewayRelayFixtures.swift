// GatewayRelayFixtures.swift

@testable import BattyKit
@testable import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol

nonisolated enum GatewayRelayFixtures {
    /// Every field set and non-zero, so a dropped field shows.
    static let usage = TerminalUsage(
        active: 3, activeLimit: 32, agentActive: 2, agentLimit: 16, createsRemaining: 1, refillSeconds: 9,
        server: ServerUsage(active: 7, limit: 128)
    )
}
