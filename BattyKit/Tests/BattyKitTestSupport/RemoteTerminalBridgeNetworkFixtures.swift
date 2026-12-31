// RemoteTerminalBridgeNetworkFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated extension RemoteTerminalBridgeFixtures {
    static let lost = GatewayStreamEnded.Reason.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost"))
}
