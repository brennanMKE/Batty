// RemoteTerminalGroups.swift

import BelfryProtocol
import Foundation

extension Notification.Name {
    /// ⌘U, Window › Show Remote Terminals and the Command Palette.
    public static let battyToggleRemoteTerminals = Notification.Name("co.sstools.Batty.toggleRemoteTerminals")
    /// The remote gate closed (the server list was cleared), so an open
    /// Remote Terminals popover closes and doesn't come back forced open.
    public static let battyRemoteTerminalsGateClosed = Notification.Name("co.sstools.Batty.remoteTerminalsGateClosed")
}

/// Which remote terminals the Remote Terminals toolbar item counts: the
/// design's groups 1–4. Only groups 1–3 make the item appear.
nonisolated enum RemoteTerminalGroup: Sendable, Equatable {
    /// A remote Tab shows it in some Window here.
    case openHere
    /// This Mac started it and it still runs, with or without a Tab.
    case startedHere
    /// This Mac started it, it ended, and nobody here has seen that yet.
    case endedUnseen
    /// Everything else this Mac may see.
    case other

    var isActive: Bool { self != .other }
}

/// The popover's two sections. The Disconnected one is wider than
/// `RemoteTerminalOwnership.listsAsDisconnected`, which Reconnect goes by.
nonisolated enum RemoteTerminalSection: Int, Sendable, CaseIterable {
    /// A Tab in this Batty shows the terminal, whoever controls it.
    case connected
    /// Every other terminal this Mac may see.
    case disconnected

    /// Stable, unlocalized; the end of the header's accessibility identifier.
    var accessibilityID: String {
        switch self {
        case .connected: "connected"
        case .disconnected: "disconnected"
        }
    }

    var title: String {
        switch self {
        case .connected: String(localized: "Connected", comment: "Remote Terminals popover: section of the terminals that a Tab here shows")
        case .disconnected: String(localized: "Disconnected", comment: "Remote Terminals popover: section of all terminals that no Tab here shows")
        }
    }
}

/// A terminal's place in its section, first to last.
nonisolated enum RemoteTerminalPlace: Int, Sendable, Comparable {
    case needsYou, running, ended

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The Remote Terminals toolbar icon's color.
nonisolated enum RemoteTerminalsTint: Sendable, Equatable {
    case plain
    /// A terminal needs the user, or an agent's terminal failed.
    case accent
    /// A terminal of this Mac runs on a server without a Tab.
    case warning
}

nonisolated enum RemoteTerminalGroups {
    /// `isPromoted` lets a running group-4 terminal count as started here:
    /// `RemoteTerminalRegistry.isPromoted`.
    static func classify(_ terminal: TerminalInfo, mine: Bool, openHere: Bool, endedUnseen: Bool,
                         isPromoted: Bool = false) -> RemoteTerminalGroup {
        if openHere { return .openHere }
        let running = terminal.isLive
        if mine && running { return .startedHere }
        if mine && !running && endedUnseen { return .endedUnseen }
        if isPromoted && running { return .startedHere }
        return .other
    }

    static func needsYou(_ terminal: TerminalInfo) -> Bool {
        terminal.attention.level != .none
    }

    static func isAgent(_ terminal: TerminalInfo) -> Bool {
        terminal.purpose == .agent
    }

    static func accessibilityValue(active: Int, needsYou: Int, disconnected: Int = 0) -> String {
        RemoteTerminalListStrings.toolbarAccessibilityValue(active: active, needsYou: needsYou, disconnected: disconnected)
    }

    /// The accent wins: a program waits for the user now, while a dropped
    /// terminal goes on working.
    static func tint(needsYou: Int, agentFailed: Bool, hasDropped: Bool) -> RemoteTerminalsTint {
        if needsYou > 0 || agentFailed { return .accent }
        return hasDropped ? .warning : .plain
    }
}

/// Shown only with the remote gate open, and then only while something is
/// active, the user chose Always show, or ⌘U opened its popover.
nonisolated enum RemoteTerminalsToolbarVisibility {
    static func isVisible(gateOpen: Bool, activeCount: Int, alwaysShow: Bool, forcedOpen: Bool) -> Bool {
        gateOpen && (activeCount > 0 || alwaysShow || forcedOpen)
    }
}
