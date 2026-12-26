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
    /// Everything else this Mac may see; listed only under Show All.
    case other

    var isActive: Bool { self != .other }
}

/// The popover's sub-headers inside each server's section, in order.
nonisolated enum RemoteTerminalPopoverGroup: Int, Sendable, Equatable, Comparable, CaseIterable {
    case needsYou, agents, disconnected, running, ended, others

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Stable, unlocalized; the sub-header's accessibility identifier suffix.
    var accessibilityID: String {
        switch self {
        case .needsYou: "needsYou"
        case .disconnected: "disconnected"
        case .agents: "agents"
        case .running: "running"
        case .ended: "ended"
        case .others: "others"
        }
    }

    var title: String {
        switch self {
        case .needsYou: String(localized: "Needs You", comment: "Remote Terminals popover: terminals waiting for a person")
        case .disconnected: RemoteTerminalListStrings.disconnectedGroupTitle
        case .agents: String(localized: "Agents", comment: "Remote Terminals popover: terminals agents work in")
        case .running: String(localized: "Running", comment: "Remote Terminals popover: running terminals")
        case .ended: String(localized: "Ended", comment: "Remote Terminals popover: ended terminals")
        case .others: String(localized: "Others", comment: "Remote Terminals popover: other terminals on the server, under Show All")
        }
    }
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

    /// Nil for a group-4 terminal while Show All is off. `disconnected` is
    /// `RemoteTerminalOwnership.listsAsDisconnected`'s answer for it.
    /// `endedAgent`: one that ended but is still listed as an agent
    /// (`RemoteTerminalRegistry.Listed.isListedEndedAgent`), whatever it last asked.
    static func popoverGroup(_ terminal: TerminalInfo, group: RemoteTerminalGroup, showAll: Bool,
                             disconnected: Bool = false, endedAgent: Bool = false) -> RemoteTerminalPopoverGroup? {
        if endedAgent { return .agents }
        guard group.isActive else { return showAll ? .others : nil }
        if needsYou(terminal) { return .needsYou }
        if disconnected { return .disconnected }
        guard terminal.isLive else { return .ended }
        return isAgent(terminal) ? .agents : .running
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
