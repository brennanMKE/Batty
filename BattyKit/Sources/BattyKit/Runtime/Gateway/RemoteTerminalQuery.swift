// RemoteTerminalQuery.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// The per-server reads the Remote Terminals list and the `batty remote`
/// verbs share.
nonisolated enum RemoteTerminalQuery {
    static func terminals(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> Result<[TerminalInfo], GatewayCallError> {
        do {
            guard case .terminals(let list) = try await calls.call(.terminals(target, labels: [:])) else {
                return .failure(.other("unexpected reply"))
            }
            return .success(list)
        } catch {
            return .failure(error)
        }
    }

    static func device(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> Result<DeviceInfo, GatewayCallError> {
        do {
            guard case .device(let info) = try await calls.call(.device(target)) else {
                return .failure(.other("unexpected reply"))
            }
            return .success(info)
        } catch {
            return .failure(error)
        }
    }
}
