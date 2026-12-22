// RemoteTerminalTypes.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated extension TerminalInfo {
    /// Running, or in a state this build doesn't know from a newer Belfry: neither is known to
    /// have exited, so the terminal lists as running.
    var isLive: Bool {
        switch state {
        case .running, .unknown: true
        case .exited: false
        }
    }

    /// A kind or state this build doesn't know lists, but is never offered Control or Observe.
    var isAttachable: Bool {
        if case .unknown = kind { return false }
        if case .unknown = state { return false }
        return true
    }
}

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
    /// `terminalDescription` is normalized when sent.
    case create(workingDirectory: String?, command: String?, labels: [String: String], tags: [String] = [], terminalDescription: String? = nil)
    case attach(terminalID: String, role: TerminalRole)
    /// Reattaches a Tab saved in the layout snapshot. The server is asked
    /// first: a terminal that ended or is gone shows that state, and the Tab
    /// attaches as controller only when `savedRole` is controller and no
    /// other client holds control.
    case restore(terminalID: String, savedRole: TerminalRole)
    /// A Project's saved Tab: reconnects to this Mac's running terminal for
    /// it, observes one another device made, else creates one.
    case projectSlot(ProjectSlotRequest)
}

/// A Project Tab's terminal on its server, found again by its Tab id, or by
/// its position while that is known to be the one it was created at.
public nonisolated struct ProjectSlotRequest: Sendable, Equatable {
    public static let projectLabel = "batty.project"
    public static let slotLabel = "batty.slot"

    public var labels: [String: String]
    public var workingDirectory: String?
    /// The saved Tab's id, also in `tags`.
    public var tabID: UUID?
    /// The Project's `modifiedAt`: a terminal's position label can be trusted
    /// only when the terminal is newer.
    public var layoutModifiedAt: Date?
    /// Sent on create only (`BelfryTerminalTags`).
    public var tags: [String]
    /// The Tab's saved title, sent on create only as the terminal's
    /// description (normalized when sent).
    public var terminalDescription: String?

    public init(labels: [String: String], workingDirectory: String?, tags: [String] = [], terminalDescription: String? = nil,
                tabID: UUID? = nil, layoutModifiedAt: Date? = nil) {
        self.tabID = tabID
        self.layoutModifiedAt = layoutModifiedAt
        self.labels = labels
        self.workingDirectory = workingDirectory
        self.tags = tags
        self.terminalDescription = terminalDescription
    }

    public init(projectID: UUID, paneIndex: Int, tabIndex: Int, workingDirectory: String?, projectName: String? = nil,
                terminalDescription: String? = nil, tabID: UUID? = nil, layoutModifiedAt: Date? = nil) {
        self.init(
            labels: [Self.projectLabel: projectID.uuidString.lowercased(), Self.slotLabel: "\(paneIndex).\(tabIndex)"],
            workingDirectory: workingDirectory,
            tags: (projectName.map(BelfryTerminalTags.project(named:)) ?? []) + (tabID.map { [BelfryTerminalTags.tab($0)] } ?? []),
            terminalDescription: terminalDescription, tabID: tabID, layoutModifiedAt: layoutModifiedAt)
    }

    /// Covers the difference between a server's clock and this Mac's.
    static let positionMargin: TimeInterval = 60

    /// Whether a terminal's `batty.slot` still names its place in a layout
    /// saved at `modifiedAt`. An unknown time is a guess, so false.
    static func positionIsSafe(createdAt: Date?, layoutModifiedAt: Date?) -> Bool {
        guard let createdAt, let layoutModifiedAt else { return false }
        return createdAt.timeIntervalSince(layoutModifiedAt) > positionMargin
    }

    /// The Pane and Tab indices of a `batty.slot` value (`"<pane>.<tab>"`).
    public static func parseSlot(_ label: String) -> (pane: Int, tab: Int)? {
        let parts = label.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let pane = Int(parts[0]), let tab = Int(parts[1]), pane >= 0, tab >= 0 else { return nil }
        return (pane, tab)
    }
}

/// Who started a Project slot's terminal that this Mac observes.
public nonisolated enum RemoteSlotOrigin: Sendable, Equatable {
    /// Another paired device, by the name it paired with.
    case device(name: String)
    /// A client on the server's own Mac, or a creator the server didn't report.
    case server

    static func of(_ creator: TerminalCreator?) -> RemoteSlotOrigin {
        if case .device(let name, _) = creator { return .device(name: name) }
        return .server
    }
}

/// A Project slot's terminal that another device (or the server) started,
/// which this Mac observes and may replace with its own (Start My Own).
public nonisolated struct ObservedSlot: Sendable, Equatable {
    public var origin: RemoteSlotOrigin
    /// The `batty.project` and `batty.slot` label values; a terminal ⌘T
    /// started has no slot.
    public var projectID: String
    public var slot: String?
    /// The saved Tab the terminal is tagged for.
    public var tabID: UUID?
    public var createdAt: Date?

    public init(origin: RemoteSlotOrigin, projectID: String, slot: String?, tabID: UUID? = nil, createdAt: Date? = nil) {
        self.origin = origin
        self.projectID = projectID
        self.slot = slot
        self.tabID = tabID
        self.createdAt = createdAt
    }

    /// Nil unless `info` carries the Project label and a slot label or Tab
    /// tag, and isn't this app's own
    /// (`RemoteTerminalOwnership.isOwn`); with no key hash to compare,
    /// nothing is offered.
    static func of(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> ObservedSlot? {
        guard let myKeyHash,
              let projectID = info.labels[ProjectSlotRequest.projectLabel],
              case let (slot, tabID) = (info.labels[ProjectSlotRequest.slotLabel], BelfryTerminalTags.tabID(in: info.tags)),
              slot != nil || tabID != nil,
              !RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: myClient) else { return nil }
        return ObservedSlot(origin: RemoteSlotOrigin.of(info.creator), projectID: projectID, slot: slot, tabID: tabID, createdAt: info.createdAt)
    }
}

/// How a Project slot found its terminal.
public nonisolated enum SlotResolution: Sendable, Equatable {
    /// This Mac's own terminal, still running.
    case reconnected
    /// A terminal another client controls, or another device made.
    case observing
    case created
    /// Created although the Project has a running terminal that may be this
    /// Tab's: it has no Tab id and its position can't be trusted. `own` is
    /// false when another device started every such terminal. The startup
    /// command isn't typed, since it may still be running there.
    case createdBesideEarlier(own: Bool)
}

/// Which terminals are this app's own, and which of them nobody holds.
/// The device key is the identity; `client` (self-declared, never a
/// credential) only narrows it, separating apps that share one key.
nonisolated enum RemoteTerminalOwnership {
    /// Created with this Mac's device key and a `client` that is this app's
    /// name or nil (terminals from before Belfry 0109), or by a local client
    /// with this app's name. A nil creator, or no key to compare, is never own.
    static func isOwn(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> Bool {
        switch info.creator {
        case .device(_, let keyHash):
            guard let myKeyHash, keyHash == myKeyHash else { return false }
            return info.client == nil || info.client == myClient
        case .local(let client):
            return client == myClient
        case .unknown, nil:
            return false
        }
    }

    /// No client controls it, or only this Mac's own key does (a stale
    /// stream from before a quit, as `RemoteAttachRole.Control.mine`).
    static func isDisconnected(_ info: TerminalInfo, myKeyHash: String?) -> Bool {
        if info.controller == nil && info.controlledBy == nil { return true }
        guard let myKeyHash else { return false }
        return info.isControlled(byDevice: myKeyHash)
    }

    static func isReconnectable(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> Bool {
        info.state == .running && isOwn(info, myKeyHash: myKeyHash, myClient: myClient)
    }

    /// Waiting to be reconnected: this app's own running interactive
    /// terminal that no other client controls and no Tab here shows. The one
    /// rule behind the Remote Terminals list's Disconnected group and
    /// `batty remote list --disconnected`.
    static func listsAsDisconnected(_ info: TerminalInfo, myKeyHash: String?, myClient: String, shownHere: Bool) -> Bool {
        isReconnectable(info, myKeyHash: myKeyHash, myClient: myClient)
            && isDisconnected(info, myKeyHash: myKeyHash)
            && !shownHere
            && info.purpose == .interactive
    }

    /// The candidate with the newest input, else output, else creation;
    /// ties go to the smaller id, so the pick is deterministic.
    static func newestDisconnected<T>(_ candidates: [T], info: (T) -> TerminalInfo) -> T? {
        candidates.min { isNewer(info($0), info($1)) }
    }

    /// `candidates` in `newestDisconnected`'s order, newest first.
    static func newestFirst<T>(_ candidates: [T], info: (T) -> TerminalInfo) -> [T] {
        candidates.sorted { isNewer(info($0), info($1)) }
    }

    private static func isNewer(_ a: TerminalInfo, _ b: TerminalInfo) -> Bool {
        let (da, db) = (activity(a), activity(b))
        return da != db ? da > db : a.id < b.id
    }

    private static func activity(_ terminal: TerminalInfo) -> Date {
        terminal.lastInputAt ?? terminal.lastOutputAt ?? terminal.createdAt
    }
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
    /// A saved Tab on a terminal this app didn't create: not restored.
    case notOwn(RemoteSlotOrigin)
    /// Released on the server (Belfry 4003): the terminal keeps running with
    /// no controller. Not reconnected until the user asks.
    case released
    /// Another client took control while the terminal had its most
    /// observers (Belfry 4004): it keeps running. Not reconnected until the
    /// user asks.
    case displaced

    /// The fix the stop's error names; `.none` when there isn't one.
    public func remedy(serverName: String) -> RemoteErrorRemedy {
        switch self {
        case .notPaired: .openSettings
        case .unavailable(let error):
            RemoteTerminalError(error, operation: .info, serverName: serverName).remedy
        case .refused, .gone, .createFailed, .notOwn, .released, .displaced: .none
        }
    }
}

public nonisolated enum RemoteConnectionState: Sendable, Equatable {
    case connecting
    case live(TerminalRole)
    case reconnecting(attempt: Int)
    /// The server can't be reached on the network this Mac is on, or the Mac
    /// has no network: no retries until the network changes. The terminal
    /// keeps running on the server.
    case unreachable
    case stopped(RemoteStopReason)
    case ended(exitCode: Int32)

    /// Disconnect, not Close, is what closing such a Tab does.
    public var isConnectedOrConnecting: Bool {
        switch self {
        case .connecting, .live, .reconnecting, .unreachable: true
        case .stopped, .ended: false
        }
    }
}

nonisolated enum RemoteRetryDecision: Sendable, Equatable {
    case retry
    case stop(RemoteStopReason)
    /// Another client controls the terminal: attach as observer at once.
    case observe
    /// The server is restarting in place (1013): reconnect without waiting.
    case reconnectNow
}

/// A reconnect whose replay started after the output this Tab last saw:
/// `droppedBytes` fell out of the server's replay buffer meanwhile.
public nonisolated struct RemoteMissedOutput: Sendable, Equatable {
    /// Bumped on each such reconnect, so each one is reported once.
    public var sequence: Int
    public var droppedBytes: UInt64

    public init(sequence: Int, droppedBytes: UInt64) {
        self.sequence = sequence
        self.droppedBytes = droppedBytes
    }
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
            if error.isDetached { return .stop(.released) }
            if error.isDisplaced { return .stop(.displaced) }
            if error.isServerRestarting { return .reconnectNow }
            switch error {
            case .notPaired:
                return .stop(.notPaired)
            case .belfry(.http(let status, _)) where status == 404:
                return .stop(.gone)
            case .belfry(.http(let status, let message)) where status == 403 || status == 409:
                return .stop(.refused(message))
            case .belfry(.unauthorized), .belfry(.protocolMismatch), .keyUnavailable, .storeUnreadable, .noAddress,
                 .pairing, .nameTaken, .invalidName, .dataRequestFailed, .dataSubscriptionNotLive, .signInRequired:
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
    /// `startOwnError` is a failed Start My Own's create and
    /// `takeControlError` a failed Take Control, each shown while the Tab is
    /// back to observing. `control` names who holds control. `forgetError`
    /// is a refused Forget, shown while the Tab stays ended.
    public static func statusLine(
        _ state: RemoteConnectionState, server: String, observedSlot: ObservedSlot? = nil, startOwnError: GatewayCallError? = nil,
        takeControlError: RemoteStopReason? = nil, control: RemoteControlInfo? = nil, forgetError: GatewayCallError? = nil,
        hint: RemoteLocalNetworkHint? = nil, slotResolution: SlotResolution? = nil
    ) -> String {
        if case .ended = state, let forgetError { return forgetText(forgetError, server: server) }
        if case .live(.observer) = state {
            if let takeControlError { return takeControlText(takeControlError, server: server) }
            if let startOwnError { return RemoteTerminalError(startOwnError, operation: .create, serverName: server).message }
        }
        switch state {
        case .live(.controller):
            if let agent = control?.agent { return String(localized: "You took over from \(agent.agent)") }
            if case .createdBesideEarlier(let own) = slotResolution {
                return own
                    ? String(localized: "On \(server) · you control · an earlier terminal is under Disconnected", comment: "Remote Tab status line: a Project's Tab got a new terminal because Batty couldn't tell whether an older one of this Mac's belongs to it")
                    : String(localized: "On \(server) · you control · an earlier terminal is still running", comment: "Remote Tab status line: a Project's Tab got a new terminal because Batty couldn't tell whether another device's older one belongs to it")
            }
            return String(localized: "On \(server) · you control")
        case .live(.observer):
            switch observedSlot?.origin {
            case .device(let name)?: return String(localized: "Observing · started from \(name)")
            case .server?: return String(localized: "Observing · started on \(server)")
            case nil: break
            }
            guard let control else { return String(localized: "Observing on \(server)") }
            if control.heldByThisMac { return String(localized: "Observing · another Tab here in control") }
            if let name = control.controllerName { return String(localized: "Observing · \(name) in control") }
            if let agent = control.agent {
                if agent.creatorOnly { return String(localized: "Observing · \(agent.agent) asked not to be interrupted") }
                return String(localized: "Observing · \(agent.agent) in control")
            }
            return String(localized: "Observing · no one in control")
        default: return strip(state, server: server, hint: hint)
        }
    }

    /// The agent terminal's reason, shown under the status line.
    public static func statusSubtitle(control: RemoteControlInfo?) -> String? {
        control?.agent?.reason
    }

    /// The remote chip's tooltip and accessibility label: the title, the
    /// server, and the Tab's role or connection, at every chip width.
    public static func chipHelp(title: String, connection: RemoteConnectionState, server: String, control: RemoteControlInfo?) -> String {
        let agent = control?.agent
        let state: String = switch connection {
        case .live(.controller):
            if let agent { String(localized: "you took over from \(agent.agent)") } else { String(localized: "controller, connected") }
        case .live(.observer), .live(.unknown):
            if let control, control.heldByThisMac {
                String(localized: "observing, another Tab here in control")
            } else if let name = control?.controllerName {
                String(localized: "observing, \(name) in control")
            } else if let agent {
                String(localized: "observing, \(agent.agent) in control")
            } else {
                String(localized: "observing")
            }
        case .connecting: String(localized: "connecting")
        case .reconnecting: String(localized: "reconnecting")
        case .stopped(.released): RemoteTerminalListStrings.releasedChipState
        case .stopped(.displaced): RemoteTerminalListStrings.displacedChipState
        case .unreachable, .stopped: String(localized: "can\u{2019}t connect")
        case .ended: String(localized: "ended")
        }
        let help = String(localized: "\(title), on \(server), \(state)")
        guard let reason = agent?.reason else { return help }
        return String(localized: "\(help). Reason: \(reason)")
    }

    /// The remote chip's close button tooltip while the terminal runs.
    public static func closeHelp(server: String) -> String {
        String(localized: "Close Tab. The remote terminal keeps running on \(server).")
    }

    public static var missedOutput: String { String(localized: "Some output was missed while disconnected.") }

    static func forgetText(_ error: GatewayCallError, server: String) -> String {
        RemoteTerminalError(error, operation: .forget, serverName: server).message
    }

    static func takeControlText(_ reason: RemoteStopReason, server: String) -> String {
        switch reason {
        case .refused(let text): String(localized: "\(server) refused control: \(text)")
        case .createFailed(let error), .unavailable(let error): RemoteTerminalError(error, operation: .info, serverName: server).message
        case .gone, .notPaired, .notOwn, .released, .displaced: strip(.stopped(reason), server: server)
        }
    }

    /// `hint` explains an unreachable server known only by a `.local` name.
    public static func strip(_ state: RemoteConnectionState, server: String, hint: RemoteLocalNetworkHint? = nil) -> String {
        if case .unreachable = state, let hint {
            let parked = String(localized: "\(server) isn't reachable on this network. \(hint.reason) Batty will reconnect when the network changes.",
                                comment: "Remote Tab strip: parked Tab whose server is known only by a .local name")
            guard let suggestion = hint.suggestion else { return parked }
            return "\(parked) \(suggestion)"
        }
        return switch state {
        case .connecting: String(localized: "Connecting to \(server)…")
        case .live: ""
        case .reconnecting: String(localized: "Reconnecting to \(server)…")
        case .unreachable: String(localized: "\(server) isn't reachable on this network. Batty will reconnect when the network changes.")
        case .stopped(.gone): String(localized: "This terminal no longer exists on \(server).")
        case .stopped(.refused(let text)): String(localized: "\(server) refused the connection: \(text)")
        case .stopped(.notPaired): String(localized: "This Mac isn't paired with \(server).")
        case .stopped(.notOwn(.device(let name))): String(localized: "Started from \(name): open it again from Remote Terminals.")
        case .stopped(.notOwn(.server)): String(localized: "Started on \(server): open it again from Remote Terminals.")
        case .stopped(.createFailed(let error)): RemoteTerminalError(error, operation: .create, serverName: server).explaining(hint, serverName: server).message
        case .stopped(.unavailable(let error)): RemoteTerminalError(error, operation: .info, serverName: server).explaining(hint, serverName: server).message
        case .stopped(.released): RemoteTerminalListStrings.releasedStrip(server: server)
        case .stopped(.displaced): RemoteTerminalListStrings.displacedStrip(server: server)
        case .ended(let code): String(localized: "Ended on \(server) (exit \(code))")
        }
    }
}
