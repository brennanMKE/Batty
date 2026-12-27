// RemoteTabControl.swift

import BelfryProtocol
import Foundation

/// Who controls a terminal a remote Tab observes, from the server's list.
public nonisolated struct RemoteControlInfo: Sendable, Equatable {
    /// The controller's display name, safe to show; nil when no one controls it.
    public var controllerName: String?
    /// This Mac's device key holds control: another Tab here.
    public var heldByThisMac: Bool
    /// Another program with this Mac's key holds control, such as `belfry control`.
    public var heldByOtherProgram: Bool
    /// Whether this Mac created the terminal; nil when unknown.
    public var creatorIsMine: Bool?
    /// The user allowed this Tab for the terminal, and this Mac's key made it
    /// (`RemoteTerminalOwnership.mayControl`), through this app or another.
    public var isAgreed: Bool
    /// And allowed it to type there, so also when only the creator may: that is this Mac's key.
    public var isAgreedToControl: Bool
    /// Only its creator may control it, and that isn't this app.
    public var creatorOnlyByOther: Bool
    /// The agent's name and reason for an agent terminal.
    public var agent: RemoteAgentLabels?
    /// For a terminal of a running Project: whether the server lets this Mac
    /// take control. Nil for any other Tab.
    public var runMemberMayTake: Bool?

    public init(controllerName: String?, heldByThisMac: Bool, creatorIsMine: Bool?, creatorOnlyByOther: Bool, agent: RemoteAgentLabels? = nil, isAgreed: Bool = false, isAgreedToControl: Bool = false, runMemberMayTake: Bool? = nil, heldByOtherProgram: Bool = false) {
        self.controllerName = controllerName
        self.heldByThisMac = heldByThisMac
        self.heldByOtherProgram = heldByOtherProgram
        self.creatorIsMine = creatorIsMine
        self.creatorOnlyByOther = creatorOnlyByOther
        self.agent = agent
        self.isAgreed = isAgreed
        self.isAgreedToControl = isAgreed && isAgreedToControl
        self.runMemberMayTake = runMemberMayTake
    }

    /// Whether this Mac may control it; nil when unknown.
    public var mayControl: Bool? { runMemberMayTake ?? (isAgreed ? true : creatorIsMine) }

    /// `RemoteTerminalOwnership.isOwn` decides the creator; only key hashes
    /// make control this Mac's, never names. A device creator with no key
    /// to compare, or no creator, is unknown.
    static func of(_ info: TerminalInfo, myKeyHash: String?, myClient: String, agreed: Bool = false, toControl: Bool = false, runMember: RunMemberControl? = nil) -> RemoteControlInfo {
        let creatorIsMine: Bool? = switch info.creator {
        case .device: myKeyHash == nil ? nil : RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: myClient)
        case .local: RemoteTerminalOwnership.isOwn(info, myKeyHash: myKeyHash, myClient: myClient)
        case .unknown: false
        case nil: nil
        }
        var control = RemoteControlInfo(
            controllerName: nil,
            heldByThisMac: false,
            creatorIsMine: creatorIsMine,
            creatorOnlyByOther: info.controllerPolicy.restrictsControlToCreator && creatorIsMine != true,
            agent: RemoteAgentLabels.of(info),
            isAgreed: agreed && RemoteTerminalOwnership.mayControl(info, myKeyHash: myKeyHash, myClient: myClient, agreed: true),
            isAgreedToControl: toControl,
            runMemberMayTake: runMember?.mayTake
        )
        control.setHolder(TerminalControl(controller: info.controller, controlledBy: info.controlledBy, controllerStream: info.controllerStream),
                          terminalID: info.id, myKeyHash: myKeyHash, myClient: myClient)
        return control
    }

    /// Who controls the terminal now, from a list or a `control` frame. Leaves
    /// alone who made it and who may control it: a frame tells neither.
    @discardableResult
    mutating func setHolder(_ control: TerminalControl, terminalID: String, myKeyHash: String?, myClient: String) -> RemoteAttachRole.Control {
        let holder = RemoteAttachRole.control(control, terminalID: terminalID, myKeyHash: myKeyHash, myClient: myClient)
        controllerName = holder == .free ? nil : RunText.title(control.controller) ?? String(localized: "Another client", comment: "Stands for the name of a client that controls a remote terminal, when it has none")
        heldByThisMac = holder == .own || holder == .mine
        heldByOtherProgram = holder == .otherProgram
        return holder
    }

    /// This, but controlled by whoever `other` names.
    func withHolder(of other: RemoteControlInfo) -> RemoteControlInfo {
        var info = self
        (info.controllerName, info.heldByThisMac, info.heldByOtherProgram) = (other.controllerName, other.heldByThisMac, other.heldByOtherProgram)
        return info
    }
}

/// Another client took control from a remote Tab.
public nonisolated struct RemoteDemotion: Sendable, Equatable {
    /// Counts this Tab's demotions, so each is reported once.
    public var sequence: Int
    /// Who took control; nil when the server didn't say.
    public var controllerName: String?
}

/// The fix a failed remote Tab's error names, offered beside Try Again.
public nonisolated enum RemoteTabRemedy: Sendable, Equatable {
    case openSettings
    case signIn

    public var title: String {
        switch self {
        case .openSettings: String(localized: "Open Settings\u{2026}")
        case .signIn: String(localized: "Sign In\u{2026}")
        }
    }
}

/// Which per-Tab remote actions apply to a remote Tab right now.
public nonisolated struct RemoteTabOffers: Sendable, Equatable {
    public var control: RemoteTabControl.Action?
    /// `control`'s title for this terminal: Take Over and Hand Back on an
    /// agent terminal.
    public var controlTitle: String?
    public var tryAgain: Bool
    /// Never set without `tryAgain`.
    public var remedy: RemoteTabRemedy?
    public var forget: Bool
    /// In place of `forget`, never beside it: closing such a Tab forgets its terminal.
    public var restart = false
    /// The Tab never had a terminal, so `restart` is called Start.
    public var startsFirst = false
    public var restartTitle: String {
        startsFirst ? String(localized: "Start", comment: "Menu item: give a Tab that never started its terminal on its server")
            : String(localized: "Restart", comment: "Menu item: start the ended terminal of a Tab again on its server")
    }
    public var disconnect: Bool
    public var end: Bool

    public init(control: RemoteTabControl.Action? = nil, tryAgain: Bool = false, remedy: RemoteTabRemedy? = nil,
                forget: Bool = false, disconnect: Bool = false, end: Bool = false) {
        self.control = control
        self.controlTitle = control?.title
        self.tryAgain = tryAgain
        self.remedy = remedy
        self.forget = forget
        self.disconnect = disconnect
        self.end = end
    }

    public static let none = RemoteTabOffers()
}

/// The one rule for which per-Tab remote actions are offered (Take Control,
/// Observe Only, Try Again and its remedy, Forget, Disconnect, End Remote
/// Terminal), shared by the Tab chip's menu, the Tab menu, the Command
/// Palette and the shortcuts.
public nonisolated enum RemoteTabControl {
    public enum Action: Sendable, Equatable {
        case takeControl
        case observeOnly

        public var title: String {
            switch self {
            case .takeControl: String(localized: "Take Control")
            case .observeOnly: String(localized: "Observe Only")
            }
        }

        /// Take Over and Hand Back on an agent terminal, with an ellipsis on
        /// Take Over when the agent asked not to be interrupted (it asks).
        public func title(agent: RemoteAgentLabels?) -> String {
            guard let agent else { return title }
            switch self {
            case .takeControl: return agent.creatorOnly ? String(localized: "Take Over\u{2026}") : String(localized: "Take Over")
            case .observeOnly: return String(localized: "Hand Back")
            }
        }
    }

    /// Take Control for a live observer that may control the terminal;
    /// Observe Only for a live controller. A Project slot another device
    /// started offers Start My Own instead. An unknown creator still offers
    /// Take Control: a refusal returns the Tab to observing.
    public static func available(
        connection: RemoteConnectionState,
        observedSlot: ObservedSlot?,
        control: RemoteControlInfo?,
        gateOpen: Bool,
        canControlOnServer: Bool
    ) -> Action? {
        guard gateOpen else { return nil }
        switch connection {
        case .live(.controller):
            return .observeOnly
        case .live(.observer), .live(.unknown):
            guard observedSlot == nil, canControlOnServer else { return nil }
            if control?.mayControl == false { return nil }
            if let control, control.creatorOnlyByOther, !control.isAgreedToControl, control.runMemberMayTake != true { return nil }
            return .takeControl
        case .connecting, .reconnecting, .unreachable, .stopped, .ended:
            return nil
        }
    }

    /// The states Try Again can fix. Not a Tab that waits for the server to
    /// allow its new terminal: asking sooner gets the same answer.
    public static func canRetry(_ connection: RemoteConnectionState, createWait: RemoteCreateWait? = nil) -> Bool {
        guard createWait == nil else { return false }
        return switch connection {
        case .stopped(.createFailed(let error)): RemoteCreateFailure.of(error) == .retryable
        case .reconnecting, .unreachable, .stopped(.unavailable), .stopped(.notPaired), .stopped(.refused), .stopped(.released), .stopped(.displaced): true
        case .connecting, .live, .stopped(.gone), .stopped(.notOwn), .stopped(.notStarted), .ended: false
        }
    }

    /// The Try Again action's title: Reconnect on a released or displaced Tab.
    static func retryTitle(_ connection: RemoteConnectionState) -> String {
        if case .stopped(.released) = connection { return RemoteTerminalListStrings.reconnect }
        if case .stopped(.displaced) = connection { return RemoteTerminalListStrings.reconnect }
        return String(localized: "Try Again")
    }

    /// While a live stream can end the terminal.
    public static func canEnd(_ connection: RemoteConnectionState, terminalID: String?) -> Bool {
        guard terminalID != nil, case .live = connection else { return false }
        return true
    }

    /// Everything offered for one remote Tab. Forget applies only to an
    /// ended terminal whose record the server may still keep; Belfry lets a
    /// device forget only what it created, so another device's terminal
    /// isn't offered, and an unknown creator is (a refusal is reported).
    /// `canRestart`: the Tab is one of a running Project (`AppStateStore.canRestart`).
    public static func offers(
        connection: RemoteConnectionState,
        terminalID: String?,
        observedSlot: ObservedSlot?,
        control: RemoteControlInfo?,
        serverName: String,
        gateOpen: Bool,
        canControlOnServer: Bool,
        createWait: RemoteCreateWait? = nil,
        trouble: RemoteTabTrouble? = nil,
        canRestart: Bool = false
    ) -> RemoteTabOffers {
        guard gateOpen else { return .none }
        let tryAgain = canRetry(connection, createWait: createWait)
        var remedy: RemoteTabRemedy?
        if tryAgain, case .stopped(let reason) = connection {
            switch reason.remedy(serverName: serverName) {
            case .openSettings: remedy = .openSettings
            case .signIn: remedy = .signIn
            case .tryAgain, .none: remedy = nil
            }
        }
        switch (connection, trouble) {
        case (.unreachable, .untrusted?), (.reconnecting, .helperUnavailable?):
            if tryAgain { remedy = .openSettings }
        default: break
        }
        let ended: Bool = if case .ended = connection { true } else { false }
        let action = available(connection: connection, observedSlot: observedSlot, control: control,
                               gateOpen: gateOpen, canControlOnServer: canControlOnServer)
        var offers = RemoteTabOffers(
            control: action,
            tryAgain: tryAgain,
            remedy: remedy,
            forget: ended && terminalID != nil && control?.creatorIsMine != false,
            disconnect: connection.isConnectedOrConnecting && createWait == nil,
            end: canEnd(connection, terminalID: terminalID)
        )
        offers.controlTitle = action?.title(agent: control?.agent)
        let isNotStarted = if case .stopped(.notStarted) = connection { true } else { false }
        if canRestart, canControlOnServer, ended || isNotStarted || connection == .stopped(.gone) {
            (offers.restart, offers.startsFirst, offers.forget) = (true, isNotStarted, false)
        }
        return offers
    }
}

/// How many clients other than this Tab a remote terminal has, from its
/// listed `observerCount` and `controller`. Ending it ends their view too.
public nonisolated enum RemoteAttachedClients {
    /// A controller Tab counts every observer. An observer Tab is itself one
    /// of the observers and counts whoever controls the terminal, an agent
    /// included.
    public static func others(observerCount: Int, controller: String?, thisTabRole: TerminalRole) -> Int {
        let count: Int = switch thisTabRole {
        case .controller: observerCount
        case .observer, .unknown: observerCount - 1 + (controller != nil ? 1 : 0)
        }
        return max(0, count)
    }
}
