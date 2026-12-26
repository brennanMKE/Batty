// RemoteTerminalsMenu.swift

import BattyXPCCore
import Foundation

/// What the File menu and the Command Palette's remote entries read.
struct RemoteMenuState {
    var flags: FeatureFlags
    var optIn: Bool
    var servers: [RemoteServerRef]
    var denied: Set<String>

    @MainActor
    static func live(flags: FeatureFlags) -> RemoteMenuState {
        let directory = RemoteServerDirectory.shared
        return RemoteMenuState(
            flags: flags,
            optIn: UserDefaults.standard.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey),
            servers: directory.servers,
            denied: directory.createDenied
        )
    }

    var isVisible: Bool { RemoteTerminalsMenu.isVisible(flags: flags, optIn: optIn, servers: servers) }

    /// Open on Server is offered only when some server lets this Mac create
    /// terminals; with every server denied it could open nothing.
    var offersProjectOnServer: Bool {
        isVisible && !RemoteTerminalsMenu.createServers(servers, denied: denied).isEmpty
    }
}

/// A per-Tab remote entry in the Command Palette.
nonisolated enum RemotePaletteTabCommand: Sendable, Equatable {
    case control(RemoteTabControl.Action)
    case tryAgain
    case remedy(RemoteTabRemedy)
    case forget
    case restart
    case disconnect
    case end
}

/// A disconnected terminal the Command Palette offers to reconnect.
nonisolated struct RemotePaletteReconnect: Sendable, Equatable {
    var server: RemoteServerRef
    var terminalID: String
    var name: String
}

/// No remote entry appears without the flag, the opt-in and a paired server.
/// The one rule for every remote entry point; the Settings section alone shows
/// on the flag.
nonisolated enum RemoteTerminalsMenu {
    /// Past this many disconnected terminals the palette leaves the rest to
    /// Show Remote Terminals.
    static let paletteReconnectLimit = 8
    /// The same for running agents.
    static let paletteAgentLimit = 8

    static func isVisible(flags: FeatureFlags, optIn: Bool, servers: [RemoteServerRef]) -> Bool {
        flags.remoteTerminals && optIn && !servers.isEmpty
    }

    static func createServers(_ servers: [RemoteServerRef], denied: Set<String>) -> [RemoteServerRef] {
        servers.filter { !denied.contains($0.pin) }
    }

    @MainActor
    static func canCreate(on pin: String, state: RemoteMenuState) -> Bool {
        state.isVisible && createServers(state.servers, denied: state.denied).contains { $0.pin == pin }
    }

    @MainActor
    static func paletteCommands(
        state: RemoteMenuState,
        hasTerminalPane: Bool,
        create: @escaping @MainActor (RemoteServerRef) -> Void,
        showSheet: @escaping @MainActor () -> Void,
        showList: @escaping @MainActor () -> Void,
        listKeyHint: String? = nil,
        sheetKeyHint: String? = nil,
        createKeyHint: String? = nil,
        keyedPin: String? = nil,
        defaultPin: String? = nil,
        tab: RemoteTabOffers = .none,
        tabName: String = "",
        reconnectLast: (@MainActor () -> Void)? = nil,
        reconnectLastKeyHint: String? = nil,
        disconnected: [RemotePaletteReconnect] = [],
        reconnect: @escaping @MainActor (RemotePaletteReconnect) -> Void = { _ in },
        agents: [RemotePaletteAgent] = [],
        openAgent: @escaping @MainActor (RemotePaletteAgent) -> Void = { _ in },
        keyHint: (RemotePaletteTabCommand) -> String? = { _ in nil },
        perform: @escaping @MainActor (RemotePaletteTabCommand) -> Void = { _ in }
    ) -> [PaletteCommand] {
        guard state.isVisible else { return [] }
        let createHint = createKeyHint?.isEmpty == false ? createKeyHint : nil
        var commands: [PaletteCommand] = []
        let creatable = hasTerminalPane ? createServers(state.servers, denied: state.denied) : []
        if creatable.count == 1, let server = creatable.first {
            commands.append(PaletteCommand(
                id: "remote.new.\(server.pin)",
                title: String(localized: "New Remote Terminal", comment: "Command Palette: open a terminal on the one paired server"),
                keyHint: createHint,
                action: { create(server) }
            ))
        } else {
            for server in RemoteCreateRule.menuOrder(creatable, defaultPin: defaultPin, lastUsedPin: nil) {
                commands.append(PaletteCommand(
                    id: "remote.new.\(server.pin)",
                    title: String(localized: "New Remote Terminal on \(server.name)", comment: "Command Palette: open a terminal on the named paired server"),
                    keyHint: server.pin == keyedPin ? createHint : nil,
                    action: { create(server) }
                ))
            }
        }
        if !creatable.isEmpty {
            commands.append(PaletteCommand(
                id: "remote.new.sheet",
                title: String(localized: "New Remote Terminal\u{2026}", comment: "Command Palette: choose a server and folder for a new remote terminal"),
                keyHint: sheetKeyHint?.isEmpty == false ? sheetKeyHint : nil,
                action: showSheet
            ))
        }
        for (command, id, title) in tabEntries(tab, named: tabName) {
            let hint = keyHint(command)
            commands.append(PaletteCommand(
                id: id,
                title: title,
                keyHint: hint?.isEmpty == false ? hint : nil,
                action: { perform(command) }
            ))
        }
        if let reconnectLast {
            commands.append(PaletteCommand(
                id: "remote.reconnectLast",
                title: String(localized: "Reconnect Last Remote Terminal", comment: "Command Palette: reopen the last remote Tab closed, or the newest disconnected terminal"),
                keyHint: reconnectLastKeyHint?.isEmpty == false ? reconnectLastKeyHint : nil,
                action: reconnectLast
            ))
        }
        for entry in disconnected.prefix(paletteReconnectLimit) {
            commands.append(PaletteCommand(
                id: "remote.reconnect.\(entry.server.pin).\(entry.terminalID)",
                title: RemoteTerminalListStrings.paletteReconnectTitle(name: entry.name, server: entry.server.name),
                keyHint: nil,
                action: { reconnect(entry) }
            ))
        }
        for agent in agents.prefix(paletteAgentLimit) {
            commands.append(PaletteCommand(
                id: "remote.agent.\(agent.server.pin).\(agent.terminalID)",
                title: RemoteTerminalListStrings.paletteOpenAgentTitle(name: agent.name, server: agent.server.name),
                keyHint: nil,
                action: { openAgent(agent) }
            ))
        }
        commands.append(PaletteCommand(
            id: "remote.list",
            title: String(localized: "Show Remote Terminals", comment: "Command Palette: open the Remote Terminals popover"),
            keyHint: listKeyHint?.isEmpty == false ? listKeyHint : nil,
            action: showList
        ))
        return commands
    }

    /// The focused Tab's entries in menu order, each with its stable id.
    static func tabEntries(_ tab: RemoteTabOffers, named name: String = "") -> [(RemotePaletteTabCommand, String, String)] {
        var entries: [(RemotePaletteTabCommand, String, String)] = []
        if let control = tab.control {
            entries.append((.control(control), control == .takeControl ? "remote.takeControl" : "remote.observeOnly", tab.controlTitle ?? control.title))
        }
        if tab.tryAgain {
            entries.append((.tryAgain, "remote.tryAgain", String(localized: "Try Again", comment: "Command Palette: reconnect the focused remote Tab")))
            if let remedy = tab.remedy {
                entries.append((.remedy(remedy), remedy == .signIn ? "remote.signIn" : "remote.openSettings", remedy.title))
            }
        }
        if tab.restart {
            entries.append((.restart, "remote.restart", tab.startsFirst
                ? String(localized: "Start Tab: \(name)", comment: "Command Palette: give the focused Tab, which never started, its terminal on its server; the argument is the Tab's name")
                : String(localized: "Restart Tab: \(name)", comment: "Command Palette: start the ended terminal of the focused Tab again on its server; the argument is the Tab's name")))
        }
        if tab.forget {
            entries.append((.forget, "remote.forget", String(localized: "Forget", comment: "Command Palette: remove the focused ended remote terminal from its server's list and close the Tab")))
        }
        if tab.disconnect {
            entries.append((.disconnect, "remote.disconnect", String(localized: "Disconnect", comment: "Command Palette: close the focused remote Tab, leaving its terminal running on the server")))
        }
        if tab.end {
            entries.append((.end, "remote.end", String(localized: "End Remote Terminal", comment: "Command Palette: stop the focused remote Tab's terminal on its server")))
        }
        return entries
    }
}
