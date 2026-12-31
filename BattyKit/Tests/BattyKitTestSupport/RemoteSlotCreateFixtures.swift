// RemoteSlotCreateFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated enum RemoteSlotCreateFixtures {
    static let noAnswer = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, message: "lost")
}
