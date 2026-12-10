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
}

/// No remote entry appears without the flag, the opt-in and a paired server.
nonisolated enum RemoteTerminalsMenu {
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
        sheetKeyHint: String? = nil,
        createKeyHint: String? = nil,
        keyedPin: String? = nil,
        defaultPin: String? = nil,
        controlAction: RemoteTabControl.Action? = nil,
        controlKeyHint: String? = nil,
        performControl: @escaping @MainActor (RemoteTabControl.Action) -> Void = { _ in }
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
        if let controlAction {
            commands.append(PaletteCommand(
                id: controlAction == .takeControl ? "remote.takeControl" : "remote.observeOnly",
                title: controlAction.title,
                keyHint: controlKeyHint?.isEmpty == false ? controlKeyHint : nil,
                action: { performControl(controlAction) }
            ))
        }
        commands.append(PaletteCommand(
            id: "remote.list",
            title: String(localized: "Show Remote Terminals\u{2026}", comment: "Command Palette: list the paired servers' terminals"),
            keyHint: nil,
            action: showList
        ))
        return commands
    }
}
