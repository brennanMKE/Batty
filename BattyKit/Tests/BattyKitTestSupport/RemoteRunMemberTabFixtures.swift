// RemoteRunMemberTabFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum RemoteRunMemberTabFixtures {
    static func isWrite(_ call: GatewayCall) -> Bool {
        switch call {
        case .device, .terminals, .info, .rawOutput, .terminalStatuses: false
        default: true
        }
    }
}
