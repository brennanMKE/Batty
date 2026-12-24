// RemoteHelperProblem.swift

import BattyXPCCore
import Foundation
import GatewayProtocol

/// How the Remote Terminals helper is out of reach, for a Tab or view that needs it.
public nonisolated enum RemoteHelperOutage: Sendable, Equatable {
    case notRunning
    /// Lasts until Batty is opened again.
    case otherVersion

    /// Nil for a helper that is connected.
    init?(_ status: GatewayClient.Status) {
        switch status {
        case .connected: return nil
        case .versionMismatch: self = .otherVersion
        case .disabled, .connecting, .unavailable: self = .notRunning
        }
    }

    /// `server` is what can't be reached without it.
    func message(server: String) -> String {
        switch self {
        case .notRunning: String(localized: "Batty's background helper isn't running, so \(server) can't be reached. Batty keeps trying.")
        case .otherVersion: String(localized: "Batty's background helper is from another version. Quit and reopen Batty to reach \(server).")
        }
    }
}

/// Why the paired servers couldn't be loaded.
nonisolated enum RemoteServersLoadProblem: Sendable, Equatable {
    /// The helper isn't connected, or couldn't read this Mac's key.
    case helper(GatewayClient.Status)
    /// The helper answered, but not with the list.
    case call(GatewayCallError)

    /// The helper is out of reach, which a helper that is only starting is too.
    var mayPass: Bool {
        switch self {
        case .helper(.unavailable), .call(.gatewayUnavailable): true
        case .helper, .call: false
        }
    }

    /// For a restored view Pane, which has no name for its server.
    var viewMessage: String {
        let server = String(localized: "this view's server")
        switch self {
        case .helper(.connected(let ack)):
            guard case .failed(let reason) = ack.key else { return RemoteHelperOutage.notRunning.message(server: server) }
            return RemoteTerminalError(.keyUnavailable(reason: reason), operation: .list, serverName: server).message
        case .helper(let status):
            return (RemoteHelperOutage(status) ?? .notRunning).message(server: server)
        case .call(.gatewayUnavailable):
            return RemoteHelperOutage.notRunning.message(server: server)
        case .call(let error):
            return RemoteTerminalError(error, operation: .list, serverName: server).message
        }
    }
}

/// What the CLI and MCP say while Batty doesn't know which servers are paired. Never that none
/// are: an agent that believed it would try to pair again.
nonisolated enum RemoteHelperProblem {
    static func refusal(_ problem: RemoteServersLoadProblem?, registration: @autoclosure () -> BrokerAgentRegistrationState,
                        hadPairedServers: Bool, appName: String) -> RemoteErrorPayload {
        var refusal = describe(problem, registration: registration, appName: appName)
        // A list that can't be read may be damaged, so nothing is said of what is in it.
        let isUnreadable = if case .call(.storeUnreadable)? = problem { true } else { false }
        refusal.message += hadPairedServers && !isUnreadable
            ? " The paired servers are still there; don't pair again."
            : " Batty can't tell which servers are paired."
        return refusal
    }

    private static func describe(_ problem: RemoteServersLoadProblem?, registration: () -> BrokerAgentRegistrationState, appName: String) -> RemoteErrorPayload {
        switch problem {
        case .helper(.versionMismatch):
            return unavailable("Batty's background helper is from another version. The user has to quit and reopen Batty.", needsUser: true, detail: nil)
        case .helper(.connected(let ack)):
            guard case .failed(let reason) = ack.key else { return missing(registration(), appName: appName, detail: nil) }
            return payload(.keyUnavailable(reason: reason))
        case .helper(.unavailable(let reason)), .call(.gatewayUnavailable(let reason)):
            return missing(registration(), appName: appName, detail: reason)
        case .helper(.disabled), .helper(.connecting), nil:
            return missing(registration(), appName: appName, detail: nil)
        case .call(let error):
            return payload(error)
        }
    }

    private static func missing(_ registration: BrokerAgentRegistrationState, appName: String, detail: String?) -> RemoteErrorPayload {
        let message = switch registration {
        case .requiresApproval:
            "Batty's background helper isn't allowed to run. The user can allow \(appName) in System Settings › General › Login Items."
        case .notRegistered:
            "Batty's background helper isn't set up. The user can set it up in Settings › Advanced › Remote Terminals (Preview)."
        case .enabled, .unknown:
            "Batty's background helper isn't answering. Batty keeps trying; try again in a moment."
        }
        let needsUser = switch registration {
        case .requiresApproval, .notRegistered: true
        case .enabled, .unknown: false
        }
        return unavailable(message, needsUser: needsUser, detail: detail)
    }

    private static func unavailable(_ message: String, needsUser: Bool, detail: String?) -> RemoteErrorPayload {
        let category: RemoteErrorCategory = needsUser ? .localProblem : .retryable
        return RemoteErrorPayload(kind: RemoteErrorKind.gatewayUnavailable.rawValue, category: category.rawValue, message: message, detail: detail)
    }

    private static func payload(_ error: GatewayCallError) -> RemoteErrorPayload {
        RemoteErrorPayload(RemoteTerminalError(error, operation: .list, serverName: RemoteTerminalError.genericServerName))
    }
}
