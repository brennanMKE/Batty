// AppStateStore+RemoteAgents.swift

import BelfryProtocol
import Foundation

/// A running agent (`RemoteNamedAgent`) that the Command Palette offers to open.
nonisolated struct RemotePaletteAgent: Sendable, Equatable {
    var server: RemoteServerRef
    var terminalID: String
    var name: String
}

extension AppStateStore {
    /// The Command Palette's agents, by name. Of two with one name, the last
    /// started comes first. Read-only: asks no server.
    func remotePaletteAgents() -> [RemotePaletteAgent] {
        remoteTerminalRegistry.listed()
            .compactMap { listed in listed.agentName.map { (name: $0, listed: listed) } }
            .filter { $0.listed.terminal.state == .running && Self.canOpenAgent($0.listed) }
            .sorted { a, b in
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                if a.listed.server.name != b.listed.server.name { return a.listed.server.name < b.listed.server.name }
                return (a.listed.terminal.createdAt, a.listed.terminal.id) > (b.listed.terminal.createdAt, b.listed.terminal.id)
            }
            .map { RemotePaletteAgent(server: $0.listed.server, terminalID: $0.listed.terminal.id, name: $0.name) }
    }

    /// Goes to the Tab that shows `agent`, else opens one that watches it, as
    /// its row's button in the Remote Terminals list. By the list as it is now:
    /// if that terminal ended, the one that runs under its name takes its place,
    /// else its output is shown. False when no agent of that name is there any
    /// more, or no Tab could open. Call from user-event handlers.
    @discardableResult
    func openRemoteAgent(_ agent: RemotePaletteAgent, in window: WindowRuntime?) -> Bool {
        let named = remoteTerminalRegistry.listed().filter { $0.server.pin == agent.server.pin && $0.agentName == agent.name && Self.canOpenAgent($0) }
        let running = named.filter { $0.terminal.state == .running }
        guard let entry = running.first(where: { $0.terminal.id == agent.terminalID })
            ?? running.max(by: { ($0.terminal.createdAt, $0.terminal.id) < ($1.terminal.createdAt, $1.terminal.id) })
            ?? named.first(where: { $0.terminal.id == agent.terminalID }) else { return false }
        if let open = entry.openTab {
            revealTab(id: open.tabID, from: window)
        } else {
            guard reattachRemoteTerminal(on: entry.server, terminalID: entry.terminal.id, labels: entry.terminal.placementLabels,
                                         request: .attach(terminalID: entry.terminal.id, role: .observer),
                                         isAgreed: entry.terminal.state == .running, in: window) != nil else { return false }
        }
        remoteTerminalRegistry.noteShown(pin: entry.server.pin, terminalID: entry.terminal.id)
        return true
    }

    private static func canOpenAgent(_ listed: RemoteTerminalRegistry.Listed) -> Bool {
        listed.openTab != nil || listed.access?.offers(.observe, on: listed.terminal) == true
    }
}
