// RemoteTerminalTypes.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// A paired Belfry server, as a remote Tab names it.
public nonisolated struct RemoteServerRef: Sendable, Hashable {
    /// Hex `KeyPin` of the server.
    public var pin: String
    public var name: String

    public init(pin: String, name: String) {
        self.pin = pin
        self.name = name
    }

    var target: GatewayServerTarget { GatewayServerTarget(pin: pin) }

    /// For logs: never the whole pin.
    var logLabel: String { "\(name) \(pin.prefix(8))" }
}

public nonisolated enum RemoteTerminalRequest: Sendable, Equatable {
    /// Creates a terminal, then attaches as controller.
    case create(workingDirectory: String?, command: String?, labels: [String: String])
    case attach(terminalID: String, role: TerminalRole)
    /// Reattaches a Tab saved in the layout snapshot. The server is asked
    /// first: a terminal that ended or is gone shows that state, and the Tab
    /// attaches as controller only when `savedRole` is controller and no
    /// other client holds control.
    case restore(terminalID: String, savedRole: TerminalRole)
    /// A Project's slot: reconnects to this Mac's running terminal with the
    /// slot's labels, observes one another device made, else creates one.
    case projectSlot(ProjectSlotRequest)
}

/// A Project Tab's terminal on its server, found again by labels.
public nonisolated struct ProjectSlotRequest: Sendable, Equatable {
    public static let projectLabel = "batty.project"
    public static let slotLabel = "batty.slot"

    public var labels: [String: String]
    public var workingDirectory: String?

    public init(labels: [String: String], workingDirectory: String?) {
        self.labels = labels
        self.workingDirectory = workingDirectory
    }

    public init(projectID: UUID, paneIndex: Int, tabIndex: Int, workingDirectory: String?) {
        self.init(
            labels: [Self.projectLabel: projectID.uuidString.lowercased(), Self.slotLabel: "\(paneIndex).\(tabIndex)"],
            workingDirectory: workingDirectory)
    }
}

/// How a Project slot found its terminal.
public nonisolated enum SlotResolution: Sendable, Equatable {
    /// This Mac's own terminal, still running.
    case reconnected
    /// A terminal another client controls, or another device made.
    case observing
    case created
}

/// The one rule for which role an attach to an existing terminal takes:
/// controller only when that is wanted and no other client holds control,
/// so an attach never takes control from someone else.
nonisolated enum RemoteAttachRole {
    /// Who holds control, as this Mac sees it.
    enum Control: Sendable, Equatable {
        case free
        /// This Mac's own device key: a stale stream from before a quit, or
        /// another window on this Mac.
        case mine
        case held
    }

    /// Only `controlledBy`'s key hash makes control this Mac's own, never a
    /// name. A controller with no `controlledBy` (the server's own user, or a
    /// server older than Belfry 0082) is someone else.
    static func control(of info: TerminalInfo, myKeyHash: String?) -> Control {
        if let myKeyHash, info.isControlled(byDevice: myKeyHash) { return .mine }
        return info.controller != nil || info.controlledBy != nil ? .held : .free
    }

    static func choose(preferred: TerminalRole, info: TerminalInfo, myKeyHash: String?) -> TerminalRole {
        preferred == .controller && control(of: info, myKeyHash: myKeyHash) != .held ? .controller : .observer
    }
}

public nonisolated enum RemoteStopReason: Sendable, Equatable {
    /// The server refused the stream; its text.
    case refused(String)
    case gone
    case notPaired
    case createFailed(GatewayCallError)
    case unavailable(GatewayCallError)
}

public nonisolated enum RemoteConnectionState: Sendable, Equatable {
    case connecting
    case live(TerminalRole)
    case reconnecting(attempt: Int)
    case stopped(RemoteStopReason)
    case ended(exitCode: Int32)

    /// Disconnect, not Close, is what closing such a Tab does.
    public var isConnectedOrConnecting: Bool {
        switch self {
        case .connecting, .live, .reconnecting: true
        case .stopped, .ended: false
        }
    }
}

nonisolated enum RemoteRetryDecision: Sendable, Equatable {
    case retry
    case stop(RemoteStopReason)
    /// Another client controls the terminal: attach as observer at once.
    case observe
}

extension RemoteStopReason {
    /// The one table of which stream ends are retried. A clean finish
    /// without an exit (the server restarted) is retried too.
    nonisolated static func classify(_ reason: GatewayStreamEnded.Reason) -> RemoteRetryDecision {
        switch reason {
        case .finished:
            return .retry
        case .refused(let text):
            return .stop(.refused(text))
        case .gone:
            return .stop(.gone)
        case .controlled:
            return .observe
        case .failed(let error):
            switch error {
            case .notPaired:
                return .stop(.notPaired)
            case .belfry(.http(let status, _)) where status == 404:
                return .stop(.gone)
            case .belfry(.http(let status, let message)) where status == 403 || status == 409:
                return .stop(.refused(message))
            case .belfry(.unauthorized), .belfry(.protocolMismatch), .keyUnavailable, .storeUnreadable, .noAddress,
                 .pairing, .nameTaken, .invalidName, .dataRequestFailed, .dataSubscriptionNotLive:
                return .stop(.unavailable(error))
            case .belfry, .transport, .storeUnwritable, .responseTooLarge, .gatewayUnavailable, .other:
                return .retry
            }
        }
    }
}

/// The strip and status-line sentences. Failures that carry a
/// `GatewayCallError` use #0829's `RemoteTerminalError` wording.
public nonisolated enum RemoteTabStatusText {
    public static func statusLine(_ state: RemoteConnectionState, server: String) -> String {
        switch state {
        case .live(.controller): String(localized: "Connected to \(server)")
        case .live(.observer): String(localized: "Observing on \(server)")
        default: strip(state, server: server)
        }
    }

    public static func strip(_ state: RemoteConnectionState, server: String) -> String {
        switch state {
        case .connecting: String(localized: "Connecting to \(server)…")
        case .live: ""
        case .reconnecting: String(localized: "Reconnecting to \(server)…")
        case .stopped(.gone): String(localized: "This terminal no longer exists on \(server).")
        case .stopped(.refused(let text)): String(localized: "\(server) refused the connection: \(text)")
        case .stopped(.notPaired): String(localized: "This Mac isn't paired with \(server).")
        case .stopped(.createFailed(let error)): RemoteTerminalError(error, operation: .create, serverName: server).message
        case .stopped(.unavailable(let error)): RemoteTerminalError(error, operation: .info, serverName: server).message
        case .ended(let code): String(localized: "Ended on \(server) (exit \(code))")
        }
    }
}
