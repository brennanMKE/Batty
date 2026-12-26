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

    /// Whether the server was reached: a reply, or an error of its own, a
    /// refusal included.
    static func isAnswer<Reply>(_ result: Result<Reply, GatewayCallError>) -> Bool {
        switch result {
        case .success, .failure(.belfry): true
        case .failure: false
        }
    }

    static func info(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> ServerInfo? {
        guard case .info(let info)? = try? await calls.call(.info(target)) else { return nil }
        return info
    }

    /// `info` is the one request that needs no sign-in.
    static func answersInfo(_ calls: any GatewayCalling, _ target: GatewayServerTarget) async -> Bool {
        do {
            return isAnswer(.success(try await calls.call(.info(target))))
        } catch {
            return isAnswer(Result<GatewayReply, GatewayCallError>.failure(error))
        }
    }

    /// Asks in chunks of `TerminalStatusRequest.maxIDs`; any chunk failing fails the lookup.
    static func statuses(_ calls: any GatewayCalling, _ target: GatewayServerTarget, ids: [String]) async -> Result<[TerminalRecordStatus], GatewayCallError> {
        var all: [TerminalRecordStatus] = []
        var start = ids.startIndex
        while start < ids.endIndex {
            let end = min(start + TerminalStatusRequest.maxIDs, ids.endIndex)
            do {
                guard case .terminalStatuses(let answer) = try await calls.call(.terminalStatuses(target, ids: Array(ids[start..<end]))) else {
                    return .failure(.other("unexpected reply"))
                }
                all += answer
            } catch {
                return .failure(error)
            }
            start = end
        }
        return .success(all)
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
