// RemoteTabControl.swift

import BelfryProtocol
import Foundation

/// Who controls a terminal a remote Tab observes, from the server's list.
public nonisolated struct RemoteControlInfo: Sendable, Equatable {
    /// The controller's display name; nil when no one controls it.
    public var controllerName: String?
    /// This Mac's device key holds control: another Tab here.
    public var heldByThisMac: Bool
    /// Whether this Mac created the terminal; nil when unknown.
    public var creatorIsMine: Bool?
    /// Only its creator may control it, and that isn't this Mac.
    public var creatorOnlyByOther: Bool

    public init(controllerName: String?, heldByThisMac: Bool, creatorIsMine: Bool?, creatorOnlyByOther: Bool) {
        self.controllerName = controllerName
        self.heldByThisMac = heldByThisMac
        self.creatorIsMine = creatorIsMine
        self.creatorOnlyByOther = creatorOnlyByOther
    }

    /// Only key hashes make a terminal or its control this Mac's, never names.
    static func of(_ info: TerminalInfo, myKeyHash: String?) -> RemoteControlInfo {
        let creatorIsMine: Bool? = switch info.creator {
        case .device(_, let keyHash): myKeyHash.map { $0 == keyHash }
        case .local: false
        case nil: nil
        }
        return RemoteControlInfo(
            controllerName: info.controller,
            heldByThisMac: RemoteAttachRole.control(of: info, myKeyHash: myKeyHash) == .mine,
            creatorIsMine: creatorIsMine,
            creatorOnlyByOther: info.controllerPolicy == .creatorOnly && creatorIsMine != true
        )
    }
}

/// Another client took control from a remote Tab.
public nonisolated struct RemoteDemotion: Sendable, Equatable {
    /// Counts this Tab's demotions, so each is reported once.
    public var sequence: Int
    /// Who took control; nil when the server didn't say.
    public var controllerName: String?
}

/// Take Control and Observe Only: the one rule for when each is offered,
/// shared by the Tab chip's menu, the Tab menu, the Command Palette and
/// the shortcuts.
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
        case .live(.observer):
            guard observedSlot == nil, canControlOnServer else { return nil }
            if control?.creatorIsMine == false || control?.creatorOnlyByOther == true { return nil }
            return .takeControl
        case .connecting, .reconnecting, .unreachable, .stopped, .ended:
            return nil
        }
    }
}
