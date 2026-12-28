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

    /// Stands in for a restored server's name while none is known.
    static var placeholderName: String { String(localized: "server") }

    /// A server from the layout, called `savedName` until the paired servers load.
    /// The file can be edited, so a name no paired server can have counts as unknown.
    init(pin: String, savedName: String?) {
        self.init(pin: pin, name: savedName.flatMap(Self.storable) ?? Self.placeholderName)
    }

    /// The name to keep in the layout; nil when none is known.
    var savedName: String? {
        name == Self.placeholderName ? nil : Self.storable(name)
    }

    /// Belfry's rule for a paired server's name. It is wider than
    /// `ServerShortName`: `belfry hosts pair` writes to the same store.
    private static func storable(_ name: String) -> String? {
        guard (1...64).contains(name.utf8.count) else { return nil }
        let allowed = name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"): true
            default: false
            }
        }
        return allowed ? name : nil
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
    /// A Project's slot: reconnects to this Mac's running terminal with the
    /// slot's labels, observes one another device made, else creates one.
    case projectSlot(ProjectSlotRequest)
    /// A terminal of a running Project, whoever started it. The server is
    /// asked before every attach, and `RunMemberControl` decides the role.
    /// Never creates one.
    case runMember(terminalID: String)
    /// A place of a running Project that has no terminal. The Tab says so, with the server's answer
    /// when it was this Mac's start that failed, and never asks the server anything. Restart gives
    /// the place a terminal, and another Tab.
    case runSlot(String, GatewayCallError?)

    /// The terminal that an attach or a restore names.
    var reopenedTerminalID: String? {
        switch self {
        case .attach(let id, _), .restore(let id, _), .runMember(let id): id
        case .create, .projectSlot, .runSlot: nil
        }
    }
}

/// A Project Tab's terminal on its server, found again by labels.
public nonisolated struct ProjectSlotRequest: Sendable, Equatable {
    public static let projectLabel = "batty.project"
    public static let slotLabel = "batty.slot"

    public var labels: [String: String]
    public var workingDirectory: String?
    /// Sent on create only (`BelfryTerminalTags`); slots are matched by labels.
    public var tags: [String]
    /// The Tab's saved title, sent on create only as the terminal's
    /// description (normalized when sent).
    public var terminalDescription: String?

    public init(labels: [String: String], workingDirectory: String?, tags: [String] = [], terminalDescription: String? = nil) {
        self.labels = labels
        self.workingDirectory = workingDirectory
        self.tags = tags
        self.terminalDescription = terminalDescription
    }

    public init(projectID: UUID, paneIndex: Int, tabIndex: Int, workingDirectory: String?, projectName: String? = nil,
                terminalDescription: String? = nil) {
        self.init(
            labels: [Self.projectLabel: projectID.uuidString.lowercased(), Self.slotLabel: "\(paneIndex).\(tabIndex)"],
            workingDirectory: workingDirectory,
            tags: projectName.map(BelfryTerminalTags.project(named:)) ?? [],
            terminalDescription: terminalDescription)
    }

    /// The Pane and Tab indices of a `batty.slot` value (`"<pane>.<tab>"`).
    public static func parseSlot(_ label: String) -> (pane: Int, tab: Int)? {
        let parts = label.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let pane = Int(parts[0]), let tab = Int(parts[1]), pane >= 0, tab >= 0 else { return nil }
        return (pane, tab)
    }
}

/// Who started a terminal that isn't this app's own.
public nonisolated enum RemoteSlotOrigin: Sendable, Equatable {
    /// Another paired device, by the name it paired with, safe to show.
    case device(name: String)
    /// A client on the server's own Mac, or a creator the server didn't report.
    case server

    static func of(_ creator: TerminalCreator?) -> RemoteSlotOrigin {
        if case .device(let name, _) = creator { return .device(name: RunText.client(name)) }
        return .server
    }
}

/// A Project slot's terminal that another device started,
/// which this Mac observes and may replace with its own (Start My Own).
public nonisolated struct ObservedSlot: Sendable, Equatable {
    public var origin: RemoteSlotOrigin
    /// The `batty.project` and `batty.slot` label values.
    public var projectID: String
    public var slot: String

    public init(origin: RemoteSlotOrigin, projectID: String, slot: String) {
        self.origin = origin
        self.projectID = projectID
        self.slot = slot
    }

    /// Nil unless `info` carries both slot labels and isn't this app's own
    /// (`RemoteTerminalOwnership.isOwn`); with no key hash to compare,
    /// nothing is offered.
    static func of(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> ObservedSlot? {
        guard let myKeyHash,
              let projectID = info.placementLabels[ProjectSlotRequest.projectLabel],
              let slot = info.placementLabels[ProjectSlotRequest.slotLabel],
              !RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: myClient) else { return nil }
        return ObservedSlot(origin: RemoteSlotOrigin.of(info.creator), projectID: projectID, slot: slot)
    }
}

extension TerminalInfo {
    /// The labels that may give it a place in a Project. A program can give
    /// any labels to a terminal it makes, so only one that a paired device
    /// made, with no `parent`, has a Project's or a slot's: the server
    /// checks a device's key, and no Batty creates on the server itself.
    nonisolated var placementLabels: [String: String] {
        if parent == nil, case .device = creator { return labels }
        let placing = [ProjectSlotRequest.projectLabel, ProjectSlotRequest.slotLabel, ProjectRuns.projectLabel, ProjectRuns.slotLabel]
        return labels.filter { !placing.contains($0.key) }
    }
}

/// Why the running Project of an ended Tab isn't running any more.
public nonisolated struct RemoteProjectEnd: Sendable, Equatable {
    enum Reason: Sendable, Equatable {
        /// Its terminals ended, or were ended.
        case ended
        /// The server restarted while it ran. Only ever the server's own word.
        case lost
        /// It runs again, with other terminals.
        case startedAgain
    }

    var reason: Reason
    /// False for a Project that isn't saved on this Mac. For `lost` that doesn't matter, only
    /// whether the server lets this Mac start terminals.
    var canOpen: Bool

    var isRunningAgain: Bool { reason == .startedAgain }

    static let ended = RemoteProjectEnd(reason: .ended, canOpen: true)
    static let lost = RemoteProjectEnd(reason: .lost, canOpen: true)
    static let startedAgain = RemoteProjectEnd(reason: .startedAgain, canOpen: true)
}

/// How a Project slot found its terminal.
public nonisolated enum SlotResolution: Sendable, Equatable {
    /// This Mac's own terminal, still running.
    case reconnected
    /// A terminal another client controls, or another device made.
    case observing
    case created
}

/// Which terminals are this app's own, and which of them nobody holds.
/// The device key is the identity; `client` (self-declared, never a
/// credential) only narrows it, separating programs that share one key:
/// Batty and `belfry`, and Batty Beta and `belfry-beta`.
nonisolated enum RemoteTerminalOwnership {
    /// Created with this Mac's device key and a `client` that is this app's
    /// name or nil (terminals from before Belfry 0109). A nil creator, or no
    /// key to compare, is never own. Nor is a local client's: this app never
    /// creates on the server itself, and any program there can use its name.
    /// Nor is one with a `parent` (Belfry 0208), whatever it says of its
    /// client: a program in that terminal made it, with this Mac's key.
    static func isOwn(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> Bool {
        guard info.parent == nil else { return false }
        switch info.creator {
        case .device(_, let keyHash):
            guard let myKeyHash, keyHash == myKeyHash else { return false }
            return info.client == nil || info.client == myClient
        case .local, .unknown, nil:
            return false
        }
    }

    /// Made with this Mac's key by a program in a terminal that a device
    /// started: Belfry alone sets `parent` (0208). Never own, and false for a
    /// local creator or while this Mac's key isn't known.
    static func isStartedFromMine(_ info: TerminalInfo, myKeyHash: String?) -> Bool {
        guard info.parent != nil, let myKeyHash, case .device(_, let keyHash) = info.creator else { return false }
        return keyHash == myKeyHash
    }

    /// Whether this Mac may control it: this app's own, or one that this
    /// Mac's key made through another program, in a Tab the user allowed for
    /// it (`RemoteTabSpec.isAgreed`). Never makes a terminal own.
    static func mayControl(_ info: TerminalInfo, myKeyHash: String?, myClient: String, agreed: Bool) -> Bool {
        if isOwn(info, myKeyHash: myKeyHash, myClient: myClient) { return true }
        guard agreed, let myKeyHash, case .device(_, let keyHash) = info.creator else { return false }
        return keyHash == myKeyHash
    }

    /// No client controls it, or only a stream of this app, or one without a
    /// name that has this Mac's key (stale, from before a quit).
    static func isDisconnected(_ info: TerminalInfo, myKeyHash: String?, myClient: String) -> Bool {
        RemoteAttachRole.control(of: info, myKeyHash: myKeyHash, myClient: myClient).countsAsFree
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
            && isDisconnected(info, myKeyHash: myKeyHash, myClient: myClient)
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
        /// This app's own stream, by its name (`GatewayStreamName`): one that
        /// was lost, or that of another Tab here.
        case own
        /// This Mac's own device key, by a stream without a name: a stale one of
        /// this app, or another program's with this key (`belfry`). An older
        /// server or helper, or an older `belfry`.
        case mine
        /// This Mac's own device key, by a stream with another name: another
        /// program of this Mac.
        case otherProgram
        case held

        var countsAsFree: Bool {
            switch self {
            case .free, .own, .mine: true
            case .otherProgram, .held: false
            }
        }
    }

    /// Only `controlledBy`'s key hash makes control this Mac's own, never a
    /// name. A controller with no `controlledBy` (the server's own user, or a
    /// server older than Belfry 0082) is someone else.
    /// Without the key nobody's control is this Mac's, whatever a stream is called.
    static func control(of info: TerminalInfo, myKeyHash: String?, myClient: String) -> Control {
        control(TerminalControl(controller: info.controller, controlledBy: info.controlledBy, controllerStream: info.controllerStream),
                terminalID: info.id, myKeyHash: myKeyHash, myClient: myClient)
    }

    static func control(_ control: TerminalControl, terminalID: String, myKeyHash: String?, myClient: String) -> Control {
        if let myKeyHash, control.controlledBy?.keyHash == myKeyHash {
            guard let name = control.controllerStream else { return .mine }
            return name == ControllerStreamName.of(GatewayStreamName.of(terminalID: terminalID, client: myClient)) ? .own : .otherProgram
        }
        return control.isControlled ? .held : .free
    }

    static func choose(preferred: TerminalRole, info: TerminalInfo, myKeyHash: String?, myClient: String) -> TerminalRole {
        preferred == .controller && control(of: info, myKeyHash: myKeyHash, myClient: myClient).countsAsFree ? .controller : .observer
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
    /// The Tab's place in a running Project never got a terminal; the server's
    /// answer when this Mac knows it.
    case notStarted(GatewayCallError?)

    /// The fix the stop's error names; `.none` when there isn't one.
    public func remedy(serverName: String) -> RemoteErrorRemedy {
        switch self {
        case .notPaired: .openSettings
        case .unavailable(let error):
            RemoteTerminalError(error, operation: .info, serverName: serverName).remedy
        case .createFailed(let error):
            RemoteTerminalError(error, operation: .create, serverName: serverName).remedy
        case .refused, .gone, .notOwn, .released, .displaced, .notStarted: .none
        }
    }
}

public nonisolated enum RemoteConnectionState: Sendable, Equatable {
    case connecting
    case live(TerminalRole)
    case reconnecting(attempt: Int)
    /// The server can't be reached on the network this Mac is on, or the Mac
    /// has no network: no retries until the network changes or the server
    /// answers another request, such as the terminal list's. The terminal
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

/// What a failed create means for the Tab that asked, the one place that
/// decides it. Only for `hold` is it sent again without the user, and never
/// for an answer that leaves open whether a terminal was started.
nonisolated enum RemoteCreateFailure: Sendable, Equatable {
    /// How long the server starts no new terminal.
    enum Hold: Sendable, Equatable {
        case rate(seconds: Int)
        case restarting
    }

    /// Nothing was started, and waiting is enough.
    case hold(Hold)
    /// Nothing was started, and the user can change that: end a terminal, or
    /// sign in. The Tab stops and offers Try Again.
    case retryable
    /// No answer came, so a terminal may have been started.
    case unanswered
    case refused

    static func of(_ error: GatewayCallError) -> RemoteCreateFailure {
        switch error {
        case .belfry(.limit(.rateLimited(let seconds, _))): .hold(.rate(seconds: seconds))
        case .belfry(.http(status: 409, message: BelfryCloseReason.serverRestarting)): .hold(.restarting)
        // `atCapacity` isn't waited out: only ending a terminal helps, and
        // each try costs the server's other Tabs a create.
        case .belfry(.limit(.terminalLimit)), .belfry(.limit(.atCapacity)): .retryable
        case .belfry(.unauthorized), .signInRequired: .retryable
        case .transport, .gatewayUnavailable: .unanswered
        default: .refused
        }
    }
}

/// A reconnect after which something the user typed may not have reached the
/// program: it was sent and never confirmed, or typed while disconnected.
public nonisolated struct RemoteLostInput: Sendable, Equatable {
    /// Bumped on each such reconnect, so each one is reported once.
    public var sequence: Int
    /// The user pressed Return after that, and it wasn't sent.
    var keptReturn = false

    public init(sequence: Int) {
        self.sequence = sequence
    }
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

/// What became of the last output of a terminal that ended while its Tab was
/// away. The Tab reads it from the server once it knows of the end.
public nonisolated enum RemoteEndedOutput: Sendable, Equatable {
    /// All that the server had is shown, and nothing before it was missed.
    case complete
    /// What the server had is shown, but it had dropped earlier output.
    case partial
    /// It couldn't be read. The server still has the terminal.
    case unavailable
    /// The server no longer has it, or can't read out an ended terminal.
    case gone
}

extension RemoteStopReason {
    /// The one table of which stream ends are retried. A clean finish
    /// without an exit (the server restarted) is retried too.
    nonisolated static func classify(_ reason: GatewayStreamEnded.Reason) -> RemoteRetryDecision {
        switch reason {
        case .finished:
            return .retry
        case .refused(let text):
            return .stop(refusal(text))
        case .gone:
            return .stop(.gone)
        case .controlled:
            return .observe
        case .failed(let error):
            if error.isDetached { return .stop(.released) }
            if error.isDisplaced { return .stop(.displaced) }
            if error.isServerRestarting { return .reconnectNow }
            if error.isUnpairedClose { return .stop(.notPaired) }
            switch error {
            case .signInRequired(let needed) where needed.isTemporary:
                return .retry
            case .notPaired:
                return .stop(.notPaired)
            case .belfry(.http(let status, _)) where status == 404:
                return .stop(.gone)
            case .belfry(.http(let status, let message)) where status == 403 || status == 409:
                return .stop(refusal(message))
            case .belfry(.unauthorized), .belfry(.protocolMismatch), .keyUnavailable, .storeUnreadable, .noAddress,
                 .pairing, .nameTaken, .invalidName, .dataRequestFailed, .dataSubscriptionNotLive, .signInRequired,
                 .runRefused, .helperTooOld:
                return .stop(.unavailable(error))
            case .belfry, .transport, .storeUnwritable, .responseTooLarge, .gatewayUnavailable, .other:
                return .retry
            }
        }
    }

    private nonisolated static func refusal(_ text: String) -> RemoteStopReason {
        BelfryPolicyClose.meansNotPaired(reason: text) ? .notPaired : .refused(text)
    }
}

/// Why a Tab that isn't connected can't get further by itself, when Batty knows it.
public nonisolated enum RemoteTabTrouble: Sendable, Equatable {
    /// Unreachable: something answers at each address, but not with a key and certificates both
    /// sides trust, or the server itself refuses this Mac's certificate. Batty still looks every
    /// 30 s, as the cause can pass.
    case untrusted(GatewayCallError)
    /// Reconnecting, and Batty's own helper has been out of reach for a while.
    case helperUnavailable(RemoteHelperOutage)
}

/// The strip and status-line sentences. Failures that carry a
/// `GatewayCallError` use #0829's `RemoteTerminalError` wording.
public nonisolated enum RemoteTabStatusText {
    /// `startOwnError` is a failed Start My Own's create and
    /// `takeControlError` a failed Take Control, each shown while the Tab is
    /// back to observing. `control` names who holds control. `forgetError`
    /// is a refused Forget, shown while the Tab stays ended, and
    /// `endedOutput` what became of the terminal's last output. `refusal` is
    /// why the server refuses a Tab that keeps trying, and `createWait` why
    /// its new terminal isn't started yet. `isSilent` is a live Tab whose
    /// server has stopped answering.
    public static func statusLine(
        _ state: RemoteConnectionState, server: String, observedSlot: ObservedSlot? = nil, startOwnError: GatewayCallError? = nil,
        takeControlError: RemoteStopReason? = nil, control: RemoteControlInfo? = nil, forgetError: GatewayCallError? = nil,
        endedOutput: RemoteEndedOutput? = nil, refusal: String? = nil, createWait: RemoteCreateWait? = nil, hint: RemoteLocalNetworkHint? = nil, trouble: RemoteTabTrouble? = nil, isSilent: Bool = false,
        projectEnd: RemoteProjectEnd? = nil
    ) -> String {
        if case .ended = state, let forgetError { return forgetText(forgetError, server: server) }
        if case .live = state, isSilent { return silent(server: server) }
        if case .live(.observer) = state {
            if let takeControlError { return takeControlText(takeControlError, server: server) }
            if let startOwnError { return RemoteTerminalError(startOwnError, operation: .create, serverName: server).message }
        }
        switch state {
        case .live(.controller):
            if let agent = control?.agent { return String(localized: "You took over from \(agent.agent)") }
            return String(localized: "On \(server) · you control")
        case .live(.observer):
            switch observedSlot?.origin {
            case .device(let name)?: return String(localized: "Observing · started from \(name)")
            case .server?: return String(localized: "Observing · started on \(server)")
            case nil: break
            }
            guard let control else { return String(localized: "Observing on \(server)") }
            if control.heldByThisMac { return String(localized: "Observing · another Tab here in control") }
            if control.heldByOtherProgram { return String(localized: "Observing · another program on this Mac in control") }
            if let name = control.controllerName { return String(localized: "Observing · \(name) in control") }
            if let agent = control.agent {
                if agent.creatorOnly { return String(localized: "Observing · \(agent.agent) asked not to be interrupted") }
                return String(localized: "Observing · \(agent.agent) in control")
            }
            return String(localized: "Observing · no one in control")
        default: return strip(state, server: server, endedOutput: endedOutput, refusal: refusal, createWait: createWait, hint: hint, trouble: trouble, projectEnd: projectEnd)
        }
    }

    /// The agent terminal's reason, shown under the status line.
    public static func statusSubtitle(control: RemoteControlInfo?) -> String? {
        control?.agent?.reason
    }

    /// The remote chip's tooltip and accessibility label: the title, the
    /// server, and the Tab's role or connection, at every chip width.
    public static func chipHelp(title: String, connection: RemoteConnectionState, server: String, control: RemoteControlInfo?, createWait: RemoteCreateWait? = nil) -> String {
        let agent = control?.agent
        let state: String = switch connection {
        case .live(.controller):
            if let agent { String(localized: "you took over from \(agent.agent)") } else { String(localized: "controller, connected") }
        case .live(.observer), .live(.unknown):
            if let control, control.heldByThisMac {
                String(localized: "observing, another Tab here in control")
            } else if let control, control.heldByOtherProgram {
                String(localized: "observing, another program on this Mac in control")
            } else if let name = control?.controllerName {
                String(localized: "observing, \(name) in control")
            } else if let agent {
                String(localized: "observing, \(agent.agent) in control")
            } else {
                String(localized: "observing")
            }
        case .connecting: String(localized: "connecting")
        case .reconnecting: createWait == nil ? String(localized: "reconnecting") : String(localized: "waiting to start")
        case .stopped(.released): RemoteTerminalListStrings.releasedChipState
        case .stopped(.displaced): RemoteTerminalListStrings.displacedChipState
        case .stopped(.notStarted): String(localized: "not started", comment: "In a Tab's tooltip: its place in a running Project has no terminal yet")
        case .unreachable, .stopped: String(localized: "can\u{2019}t connect")
        case .ended: String(localized: "ended")
        }
        let help = String(localized: "\(title), on \(server), \(state)")
        guard let reason = agent?.reason else { return help }
        return String(localized: "\(help). Reason: \(reason)")
    }

    /// The remote chip's close button tooltip while the terminal runs.
    static func closeHelp(_ effect: RemoteCloseEffect, server: String) -> String {
        switch effect {
        case .ends: String(localized: "Close Tab. Ends the terminal on \(server).")
        case .disconnects: String(localized: "Disconnect. The terminal keeps running on \(server).")
        case .onlyCloses: String(localized: "Close Tab. The remote terminal keeps running on \(server).")
        }
    }

    static var closing: String { String(localized: "Closing\u{2026}", comment: "Tooltip of a remote Tab whose terminal is being ended") }

    static func notEndedUsedElsewhere(server: String) -> String {
        String(localized: "The terminal wasn\u{2019}t ended: something else on \(server) uses it now.")
    }

    static func notEndedCouldNotCheck(server: String) -> String {
        String(localized: "The terminal wasn\u{2019}t ended: Batty couldn\u{2019}t check who uses it on \(server).")
    }

    static func notEndedCouldNotTell(server: String) -> String {
        String(localized: "The terminal wasn\u{2019}t ended: Batty couldn\u{2019}t tell whether a program is running in it on \(server).")
    }

    static func notEndedProgramRuns(server: String) -> String {
        String(localized: "The terminal wasn\u{2019}t ended: a program is running in it on \(server) now.")
    }

    static func endNotAnswered(server: String) -> String {
        String(localized: "\(server) didn\u{2019}t answer. The terminal may still be running, or end in a moment.")
    }

    static func pathCopied(server: String) -> String { String(localized: "Path on \(server) copied") }

    static func fileOnlyOnThisMac(server: String) -> String {
        String(localized: "This file is only on this Mac. Save it in a folder that syncs with \(server), then drop or paste it from there.")
    }

    static func lookingForLocalhost(_ link: LoopbackLink, server: String) -> String {
        String(localized: "Looking for \(link.address) on \(server)…")
    }

    static func openedOnTailnet(_ link: LoopbackLink, server: String) -> String {
        String(localized: "Opened \(link.address) on \(server) at its tailnet address")
    }

    static func localhostNotOpened(_ link: LoopbackLink, server: String) -> PaneNotice {
        guard link.canBeShared else { return PaneNotice(message: String(localized: "Not opened: \(link.address) is on \(server), not this Mac")) }
        return PaneNotice(message: String(localized: "Not opened: \(link.address) is on \(server), not this Mac. To share it, run there:"),
                          command: "batty server share --port \(link.port) --tailnet")
    }

    static func localhostNoAnswer(_ link: LoopbackLink, server: String) -> String {
        String(localized: "Not opened: \(server) shares port \(String(link.port)), but nothing usable answers there")
    }

    static func signInReturnsToLocalhost(server: String) -> String {
        String(localized: "This sign-in returns to localhost on \(server), so it may not finish here. Use a code if it offers one.")
    }

    static func requestNotice(server: String) -> String {
        String(localized: "A program on \(server) is asking. Click the bubble on the Tab.")
    }

    /// The bubble's tooltip, and part of the chip's accessibility label.
    static func requestMark(server: String) -> String {
        String(localized: "A program on \(server) is asking for permission")
    }

    public static var missedOutput: String { String(localized: "Some output was missed while disconnected.") }

    static func lostInput(server: String) -> String {
        String(localized: "Some of what you typed may not have reached \(server).")
    }

    static func keptReturn(server: String) -> String {
        String(localized: "Some of what you typed may not have reached \(server). Check the line, then press Return again.")
    }

    /// The server left a running Project's startup command untyped. The same
    /// for a Tab that only watches.
    static func commandNotRun(server: String) -> String {
        String(localized: "The startup command didn't run: the shell on \(server) could have changed it. You can type it yourself.",
               comment: "In a Tab of a Project that runs on a server; the argument is the server's name")
    }

    /// Why, and what helps. Never the command itself.
    static func commandNotRunDetail(_ skipped: InputNotTyped) -> String {
        switch skipped.reason {
        case InputNotTyped.Reason.tab:
            String(localized: "It has a tab character, which this shell takes as the Tab key. Use spaces instead.", comment: "Why a startup command didn't run on a server")
        case InputNotTyped.Reason.tooLong:
            String(localized: "It is too long for this shell. Put it in a script on the server, and run that.", comment: "Why a startup command didn't run on a server")
        case InputNotTyped.Reason.controlCharacter:
            String(localized: "It has a control character, which this shell takes as a key.", comment: "Why a startup command didn't run on a server")
        default:
            String(localized: "This version of Batty doesn't know the server's reason.", comment: "Why a startup command didn't run on a server")
        }
    }

    /// A live Tab whose server has stopped answering.
    static func silent(server: String) -> String {
        String(localized: "\(server) isn't answering. Batty keeps trying.")
    }

    static func forgetText(_ error: GatewayCallError, server: String) -> String {
        RemoteTerminalError(error, operation: .forget, serverName: server).message
    }

    static func takeControlText(_ reason: RemoteStopReason, server: String) -> String {
        switch reason {
        case .refused(let text): String(localized: "\(server) refused control: \(text)")
        case .createFailed(let error), .unavailable(let error): RemoteTerminalError(error, operation: .info, serverName: server).message
        case .gone, .notPaired, .notOwn, .released, .displaced, .notStarted: strip(.stopped(reason), server: server)
        }
    }

    /// `hint` explains an unreachable server known only by a `.local` name.
    /// `endedOutput` says whether an ended terminal's last output is missing,
    /// `projectEnd` that the Project it belonged to isn't running either.
    public static func strip(_ state: RemoteConnectionState, server: String, endedOutput: RemoteEndedOutput? = nil, refusal: String? = nil, createWait: RemoteCreateWait? = nil, hint: RemoteLocalNetworkHint? = nil, trouble: RemoteTabTrouble? = nil, projectEnd: RemoteProjectEnd? = nil) -> String {
        let text = strip(state, server: server, endedOutput: endedOutput, refusal: refusal, createWait: createWait, hint: hint, trouble: trouble)
        guard let projectEnd else { return text }
        switch state {
        // It can't be started alone any more, so the reason doesn't matter.
        case .stopped(.notStarted): return projectText(projectEnd, server: server)
        // The restart is why it is gone.
        case .stopped(.gone) where projectEnd.reason == .lost: return projectText(projectEnd, server: server)
        case .stopped(.createFailed(let error)) where error.meansRunEnded && projectEnd.reason == .lost: return projectText(projectEnd, server: server)
        // The error's own text says to open it, which this Mac can't.
        case .stopped(.createFailed(let error)) where error.meansRunEnded && !projectEnd.canOpen:
            if projectEnd.isRunningAgain { return projectText(projectEnd, server: server) }
            return String(localized: "This Project has ended on \(server).", comment: "A new Tab couldn't join a running Project that isn't saved on this Mac; the argument is a server's name")
        case .ended, .stopped(.gone): return "\(text)\(text.hasSuffix(".") ? "" : ".") \(projectText(projectEnd, server: server))"
        default: return text
        }
    }

    private static func projectText(_ end: RemoteProjectEnd, server: String) -> String {
        switch (end.reason, end.canOpen) {
        case (.lost, true):
            String(localized: "\(server) restarted. This Project's terminals ended. Choose File \u{203A} Start Project Again.",
                   comment: "In place of a remote Tab's terminal, or after the sentence that it ended; File › Start Project Again is a menu item; the argument is a server's name")
        case (.lost, false):
            String(localized: "\(server) restarted. This Project's terminals ended.",
                   comment: "In place of a remote Tab's terminal, or after the sentence that it ended; the argument is a server's name")
        case (.ended, true):
            String(localized: "This Project isn't running on \(server) any more. Choose File \u{203A} Start Project Again.",
                   comment: "Follows the sentence that a remote Tab's terminal ended or is gone; File › Start Project Again is a menu item; the argument is a server's name")
        case (.startedAgain, true):
            String(localized: "This Project was started again on \(server). Open it to see it.",
                   comment: "Follows the sentence that a remote Tab's terminal ended or is gone; the argument is a server's name")
        case (.ended, false):
            String(localized: "This Project isn't running on \(server) any more.",
                   comment: "Follows the sentence that a remote Tab's terminal ended or is gone, when the Project was deleted; the argument is a server's name")
        case (.startedAgain, false):
            String(localized: "This Project was started again on \(server). Choose File \u{203A} Attach Project to see it.",
                   comment: "Follows the sentence that a remote Tab's terminal ended or is gone, when the Project isn't saved on this Mac; File › Attach Project is a menu item; the argument is a server's name")
        }
    }

    private static func strip(_ state: RemoteConnectionState, server: String, endedOutput: RemoteEndedOutput?, refusal: String?, createWait: RemoteCreateWait?, hint: RemoteLocalNetworkHint?, trouble: RemoteTabTrouble?) -> String {
        if case .unreachable = state, case .untrusted(let error)? = trouble {
            return RemoteTerminalError(error, operation: .info, serverName: server).message
        }
        if case .unreachable = state, let hint {
            let parked = String(localized: "\(server) isn't reachable on this network. \(hint.reason) Batty will reconnect when the network changes or \(server) is back.",
                                comment: "Remote Tab strip: parked Tab whose server is known only by a .local name")
            guard let suggestion = hint.suggestion else { return parked }
            return "\(parked) \(suggestion)"
        }
        return switch state {
        case .connecting: String(localized: "Connecting to \(server)…")
        case .live: ""
        case .reconnecting:
            if let createWait {
                waitText(createWait, server: server)
            } else if case .helperUnavailable(let outage)? = trouble {
                outage.message(server: server)
            } else if let refusal {
                String(localized: "\(server) refused the connection (\(refusal)). Batty keeps trying.")
            } else {
                String(localized: "Reconnecting to \(server)…")
            }
        case .unreachable: String(localized: "\(server) isn't reachable on this network. Batty will reconnect when the network changes or \(server) is back.")
        case .stopped(.gone): String(localized: "This terminal no longer exists on \(server).")
        case .stopped(.refused(let text)): String(localized: "\(server) refused the connection: \(text)")
        case .stopped(.notPaired): String(localized: "This Mac isn't paired with \(server).")
        case .stopped(.notOwn(.device(let name))): String(localized: "Started from \(name): open it again from Remote Terminals.")
        case .stopped(.notOwn(.server)): String(localized: "Started on \(server): open it again from Remote Terminals.")
        case .stopped(.createFailed(let error)): RemoteTerminalError(error, operation: .create, serverName: server).explaining(hint, serverName: server).message
        case .stopped(.unavailable(let error)): RemoteTerminalError(error, operation: .info, serverName: server).explaining(hint, serverName: server).message
        case .stopped(.released): RemoteTerminalListStrings.releasedStrip(server: server)
        case .stopped(.displaced): RemoteTerminalListStrings.displacedStrip(server: server)
        case .stopped(.notStarted(let error)):
            [String(localized: "Not started on \(server).", comment: "In place of a remote Tab's terminal, which a running Project never got; the argument is a server's name. The reason can follow."),
             error.map { notStartedReason($0, server: server) }].compactMap(\.self).joined(separator: " ")
        case .ended(let code): endedText(code, server: server, output: endedOutput)
        }
    }

    /// Why the server made no terminal for a Tab of a Project.
    static func notStartedReason(_ error: GatewayCallError, server: String) -> String {
        if case .runRefused(let refusal) = error, [BelfryErrorCode.limitReached, BelfryErrorCode.rateLimited, BelfryErrorCode.atCapacity].contains(refusal.code) {
            return RemoteTerminalError(.belfry(.limit(.atCapacity)), operation: .create, serverName: server).message
        }
        let shown = RemoteTerminalError(error, operation: .runs, serverName: server)
        return shown.kind == .folderMissing
            ? String(localized: "The folder doesn't exist on \(server).", comment: "Why a Tab of a Project couldn't start; the argument is a server's name")
            : shown.message
    }

    private static func waitText(_ wait: RemoteCreateWait, server: String) -> String {
        guard wait.reason == .rate else { return String(localized: "\(server) is restarting. This terminal starts as soon as it's back.") }
        let minutes = (wait.seconds + 59) / 60
        return switch wait.seconds {
        case ..<5: String(localized: "\(server) starts only a few new terminals at a time. This one starts in a few seconds.")
        case ..<60: String(localized: "\(server) starts only a few new terminals at a time. This one starts in about \(wait.seconds) seconds.")
        case 60: String(localized: "\(server) starts only a few new terminals at a time. This one starts in about a minute.")
        default: String(localized: "\(server) starts only a few new terminals at a time. This one starts in about \(minutes) minutes.")
        }
    }

    private static func endedText(_ code: Int32, server: String, output: RemoteEndedOutput?) -> String {
        let ended = String(localized: "Ended on \(server) (exit \(code))")
        return switch output {
        case nil, .complete: ended
        case .partial: String(localized: "\(ended). \(missedOutput)")
        case .unavailable: String(localized: "\(ended). Its last output couldn't be loaded. It is still on \(server).")
        case .gone: String(localized: "\(ended). Its last output couldn't be loaded.")
        }
    }
}
