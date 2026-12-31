// GatewayCallCodingFixtures.swift

@testable import BattyGatewayCore
@testable import BattyKit
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum GatewayCallCodingFixtures {
    /// A server that refused this Mac's certificate (#1290).
    static func deviceRefused(_ code: URLError.Code = .networkConnectionLost) -> GatewayCallError {
        .deviceRefused(BelfryDeviceRefused(code: code))
    }
}
