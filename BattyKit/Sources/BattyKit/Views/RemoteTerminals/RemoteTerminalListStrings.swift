// RemoteTerminalListStrings.swift

import BelfryProtocol
import Foundation

/// The Remote Terminals list's user-facing strings for the Disconnected
/// group, row tooltips and spoken labels, kept in one place.
nonisolated enum RemoteTerminalListStrings {
    static var disconnectedGroupTitle: String {
        String(localized: "Disconnected", comment: "Remote Terminals popover: own running terminals nobody controls and no Tab here shows")
    }

    static var reconnect: String {
        String(localized: "Reconnect", comment: "Remote Terminals list: open a disconnected terminal in a Tab as its controller; Remote Tab context menu: attach a released Tab again")
    }

    static func releasedStrip(server: String) -> String {
        String(localized: "Released on \(server). The terminal keeps running; Reconnect to control it again.", comment: "Remote Tab strip: the terminal was released from this Tab on another app or Mac (belfry disconnect); it still runs")
    }

    static func displacedStrip(server: String) -> String {
        String(localized: "Another client took control on \(server), and the terminal had no room left for this Tab to keep watching. The terminal keeps running; Reconnect to take control back.", comment: "Remote Tab strip: another client took control of a terminal that already had its most observers, so this Tab was detached (Belfry close 4004); it still runs")
    }

    static var displacedChipState: String {
        String(localized: "control taken, still running", comment: "Remote Tab chip tooltip: state of a Tab whose control another client took while the terminal had no room for another observer")
    }

    static var releasedChipState: String {
        String(localized: "released, still running", comment: "Remote Tab chip tooltip: state of a Tab whose terminal was released elsewhere")
    }

    static func reconnectAccessibilityLabel(name: String, host: String) -> String {
        String(localized: "Reconnect \(name) on \(host)", comment: "Remote Terminals list: spoken label of a row's Reconnect button; Command Palette: reconnect a disconnected terminal")
    }

    static func paletteReconnectTitle(name: String, server: String) -> String {
        reconnectAccessibilityLabel(name: name, host: server)
    }

    static func paletteOpenAgentTitle(name: String, server: String) -> String {
        String(localized: "Open Agent \(name) on \(server)", comment: "Command Palette: show the terminal of an agent that runs on a server; the arguments are the agent's and the server's name")
    }

    static func primaryAccessibilityLabel(title: String, name: String, host: String) -> String {
        String(localized: "\(title) \(name) on \(host)", comment: "Remote Terminals list: spoken label of a row's primary button, e.g. 'Observe build on gordon'")
    }

    static func moreActionsAccessibilityLabel(name: String) -> String {
        String(localized: "More actions for \(name)", comment: "Remote Terminals list: spoken label of a row's … menu")
    }

    static var disconnected: String {
        String(localized: "Disconnected", comment: "Remote Terminals list: status of a terminal nobody controls and no Tab here shows")
    }

    static func disconnectedSince(_ relative: String) -> String {
        String(localized: "Disconnected \(relative)", comment: "Remote Terminals list: status lead of a disconnected terminal, with when its last controller left, e.g. 'Disconnected 2 hours ago'")
    }

    static var disconnectedJustNow: String {
        String(localized: "Disconnected just now", comment: "Remote Terminals list: status lead of a terminal disconnected less than a minute ago")
    }

    static func lastOutput(_ relative: String) -> String {
        String(localized: "last output \(relative)", comment: "Remote Terminals list: when the terminal last printed, e.g. 'last output 5 minutes ago'")
    }

    static func started(_ relative: String) -> String {
        String(localized: "started \(relative)", comment: "Remote Terminals list: when the terminal started, e.g. 'started 8 min ago'")
    }

    static var openInBackground: String {
        String(localized: "Open in Background", comment: "Remote Terminals list: watch an agent's terminal in a new Tab without going to it")
    }

    static var agentRunning: String {
        String(localized: "Running", comment: "Remote Terminals list: status of an agent's terminal that runs, when nothing more is known")
    }

    static func reported(_ status: RemoteAgentStatus) -> String {
        switch status {
        case .busy: String(localized: "Busy", comment: "Remote Terminals list: status of an agent's terminal, as the agent reports it: it works on something")
        case .idle: String(localized: "Idle", comment: "Remote Terminals list: status of an agent's terminal, as the agent reports it: it waits for its next instruction")
        }
    }

    static func ended(_ relative: String, code: Int32) -> String {
        String(localized: "Ended \(relative) (exit \(code))", comment: "Remote Terminals list: when an agent's terminal ended and its exit code, e.g. 'Ended 3 hours ago (exit 1)'")
    }

    static func finished(_ relative: String) -> String {
        String(localized: "finished \(relative)", comment: "Remote Terminals list: when an idle agent finished its last turn, e.g. 'finished 12 minutes ago'")
    }

    static var reportedByAgent: String {
        String(localized: "Busy and Idle are what the agent reports", comment: "Remote Terminals list tooltip: the status Busy or Idle comes from the agent, not from the server")
    }

    static var agentLead: String {
        String(localized: "Agent", comment: "Remote Terminals list: under Needs You, begins the status line of an agent's terminal")
    }

    static var startedFromAnotherTerminal: String {
        String(localized: "Started from another terminal", comment: "Remote Terminals list: a program in one of this Mac's remote terminals started the terminal")
    }

    /// What an agent asks for; nil when it doesn't. The reason is the program's
    /// text, so it can't look like another part of the line.
    static func attention(_ attention: TerminalAttention) -> String? {
        let words: String
        switch attention.level {
        case .none: return nil
        case .question: words = String(localized: "Needs an answer", comment: "Remote Terminals list: an agent asks the user a question")
        case .approval: words = String(localized: "Needs approval", comment: "Remote Terminals list: an agent asks the user to allow something")
        case .review: words = String(localized: "Ready for review", comment: "Remote Terminals list: an agent asks the user to review its work")
        case .unknown: words = String(localized: "Needs you", comment: "Remote Terminals list: an agent needs the user, for a reason this version doesn't know")
        }
        guard let reason = RemoteNamedAgent.words(attention.reason) else { return words }
        return String(localized: "\(words): \(reason)", comment: "Remote Terminals list: what an agent needs, and the reason it gave, e.g. 'Needs approval: push to main?'")
    }

    static func onHost(_ host: String) -> String {
        String(localized: "on \(host)", comment: "Remote Terminals list: spoken part naming the row's server")
    }

    static func tooltipTitle(_ title: String) -> String {
        String(localized: "Title: \(title)", comment: "Remote Terminals list tooltip: the terminal's title")
    }

    static func tooltipID(_ id: String) -> String {
        String(localized: "ID: \(id)", comment: "Remote Terminals list tooltip: the terminal's id")
    }

    static func tooltipTags(_ tags: String) -> String {
        String(localized: "Tags: \(tags)", comment: "Remote Terminals list tooltip: the terminal's tags, comma separated")
    }

    static func tooltipClient(_ client: String) -> String {
        String(localized: "Client: \(client)", comment: "Remote Terminals list tooltip: the app that created the terminal")
    }

    static func tooltipSize(columns: Int, rows: Int) -> String {
        String(localized: "Size: \(columns)×\(rows)", comment: "Remote Terminals list tooltip: the terminal's columns × rows")
    }

    static func tooltipLastOutput(_ relative: String) -> String {
        String(localized: "Last output: \(relative)", comment: "Remote Terminals list tooltip: when an ended agent's terminal last printed")
    }

    static func tooltipLastInput(_ relative: String) -> String {
        String(localized: "Last input: \(relative)", comment: "Remote Terminals list tooltip: when someone last typed in the terminal")
    }

    /// The toolbar item's spoken value, e.g. "3 active, 1 needs you, 2 disconnected".
    static func toolbarAccessibilityValue(active: Int, needsYou: Int, disconnected: Int) -> String {
        var parts = [String(localized: "\(active) active", comment: "Remote Terminals toolbar item: the number of active terminals")]
        if needsYou > 0 {
            parts.append(String(localized: "\(needsYou) needs you", comment: "Remote Terminals toolbar item: how many terminals need a person"))
        }
        if disconnected > 0 {
            parts.append(String(localized: "\(disconnected) disconnected", comment: "Remote Terminals toolbar item: how many own terminals wait to be reconnected"))
        }
        return parts.joined(separator: ", ")
    }

    /// Full units ("5 minutes ago"), for both visible and spoken text. Never
    /// in the future: the date can come from a server whose clock is ahead.
    static func relative(_ date: Date, to now: Date) -> String {
        guard now.timeIntervalSince(date) >= 1 else {
            return String(localized: "just now", comment: "Remote Terminals list: a time less than a second ago, e.g. 'last output just now'")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
