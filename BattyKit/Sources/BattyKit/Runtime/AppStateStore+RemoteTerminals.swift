// AppStateStore+RemoteTerminals.swift

import AppKit
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteTerminals")

enum NewRemoteTerminalOutcome: Equatable {
    case presented
    /// The gate is open but there is no terminal Pane or no server allows creates.
    case unavailable
    case gateClosed
}

enum RemoteCreatePlacement: Equatable {
    case tab
    case split(SplitDirection)
}

enum RemoteCreateOutcome: Equatable {
    case created(tabID: UUID)
    /// The gate is open but there is no terminal Pane or no server allows creates.
    case unavailable
    case gateClosed
}

extension AppStateStore {
    var remoteTerminalsEnabled: Bool {
        SettingsPreference.remoteTerminalsEnabled(flags: featureFlags, defaults: preferences)
    }

    /// Opens a Tab on a terminal of a paired Belfry server. The Tab appears
    /// at once, connecting; follow `tab.remote` for its terminal id and
    /// connection. Nil when the remote gate is off, or the Pane is unknown or
    /// not a terminal Pane. `inPaneID: nil` is the key Window's focused
    /// terminal Pane. Call from user-event handlers: focus moves to the Tab.
    @discardableResult
    public func openRemoteTerminal(on server: RemoteServerRef, _ request: RemoteTerminalRequest, inPaneID paneID: UUID? = nil) -> TabRuntime? {
        openRemoteTerminal(RemoteTabSpec(server: server, request: request), inPaneID: paneID)
    }

    @discardableResult
    func openRemoteTerminal(_ spec: RemoteTabSpec, inPaneID paneID: UUID? = nil) -> TabRuntime? {
        guard remoteTerminalsEnabled else { return nil }
        guard let (window, pane) = remoteTargetPane(paneID: paneID), pane.kind == .terminal else { return nil }
        window.focusPane(id: pane.id)
        guard let tab = pane.addRemoteTab(spec) else { return nil }
        wireCreateRefusal(tab)
        logger.notice("opened remote tab \(tab.id, privacy: .public) on \(spec.server.logLabel, privacy: .public)")
        return tab
    }

    /// Creates a remote terminal at once, with no sheet: on `server` (nil:
    /// the folder rule's server) in `paneID` (nil: the focused terminal Pane
    /// of `window`, else of the key Window), in the folder the rule picks
    /// from `source` (nil: the Pane's active Tab). Call from user-event
    /// handlers: focus moves to the new Tab.
    @discardableResult
    func createRemoteTerminal(
        on server: RemoteServerRef? = nil,
        paneID: UUID? = nil,
        source: TabRuntime? = nil,
        placement: RemoteCreatePlacement = .tab,
        in window: WindowRuntime? = nil
    ) -> RemoteCreateOutcome {
        let state = remoteMenuState()
        guard state.isVisible else { return .gateClosed }
        guard let (_, pane) = remoteTargetPane(paneID: paneID, in: window), pane.kind == .terminal else { return .unavailable }
        let creatable = RemoteTerminalsMenu.createServers(state.servers, denied: state.denied)
        let src = RemoteCreateRule.source(for: source ?? pane.activeTab)
        guard let pick = RemoteCreateRule.server(
            creatable: creatable, explicit: server, source: src,
            defaultPin: RemoteCreateMemory.defaultServerPin(preferences),
            lastUsedPin: RemoteCreateMemory.lastServerPin(preferences)
        ) else { return .unavailable }
        let folder = RemoteCreateRule.folder(
            serverPin: pick.pin, source: src,
            lastFolder: RemoteCreateMemory.lastFolder(forPin: pick.pin, defaults: preferences)
        )
        let spec = remoteTabSpecFactory(pick, .create(workingDirectory: folder, command: nil, labels: [:]))
        let tab: TabRuntime?
        switch placement {
        case .tab:
            tab = openRemoteTerminal(spec, inPaneID: pane.id)
        case .split(let direction):
            tab = splitRemoteTerminal(spec, from: pane.id, direction: direction)
        }
        guard let tab else { return .unavailable }
        RemoteCreateMemory.record(pin: pick.pin, folder: folder, defaults: preferences)
        logger.notice("created remote tab in pane \(pane.id, privacy: .public) (\(String(describing: placement), privacy: .public)) on \(pick.logLabel, privacy: .public)")
        return .created(tabID: tab.id)
    }

    /// Duplicate Tab on a remote Tab: a new terminal on the same server, in
    /// the Tab's folder, in the same Pane.
    @discardableResult
    func duplicateRemoteTab(tabID: UUID) -> RemoteCreateOutcome {
        for window in windows {
            for session in window.sessions {
                for pane in session.tree.allPanes {
                    if let tab = pane.tabs.first(where: { $0.id == tabID }), let remote = tab.remote {
                        return createRemoteTerminal(on: remote.server, paneID: pane.id, source: tab)
                    }
                }
            }
        }
        return .unavailable
    }

    func isShortcutGateOpen(_ gate: ShortcutGate) -> Bool {
        switch gate {
        case .remoteTerminals: remoteMenuState().isVisible
        }
    }

    private func splitRemoteTerminal(_ spec: RemoteTabSpec, from paneID: UUID, direction: SplitDirection) -> TabRuntime? {
        guard let (window, session) = locate(paneID: paneID) else { return nil }
        let tab = TabRuntime(remote: spec)
        let isSessionSelected = window.selectedSessionID == session.id && window.isWindowVisible
        guard let newPane = session.tree.splitPane(id: paneID, direction: direction, tabs: [tab], isSessionSelected: isSessionSelected) else { return nil }
        wireCreateRefusal(tab)
        window.focusPane(id: newPane.id)
        return tab
    }

    /// A refusal for lack of create permission drops the server from every
    /// create entry until the next reload. Set before the bridge's first
    /// main-queue hop can deliver a state.
    private func wireCreateRefusal(_ tab: TabRuntime) {
        tab.remote?.onCreateRefused = { [weak self] server in
            self?.remoteServerDirectory.noteCreateRefused(pin: server.pin)
        }
    }

    func remoteMenuState() -> RemoteMenuState {
        RemoteMenuState(
            flags: featureFlags,
            optIn: preferences.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey),
            servers: remoteServerDirectory.servers,
            denied: remoteServerDirectory.createDenied
        )
    }

    /// Opens the New Remote Terminal sheet for `paneID` (nil: the focused
    /// Pane of `window`, else of the key Window), prefilled with its active
    /// Tab's folder. Call from user-event handlers.
    @discardableResult
    func presentNewRemoteTerminal(paneID: UUID?, in window: WindowRuntime? = nil) -> NewRemoteTerminalOutcome {
        let state = remoteMenuState()
        guard state.isVisible else { return .gateClosed }
        guard let (window, pane) = remoteTargetPane(paneID: paneID, in: window), pane.kind == .terminal,
              !RemoteTerminalsMenu.createServers(state.servers, denied: state.denied).isEmpty
        else { return .unavailable }
        window.remoteSheet = .newTerminal(preselectedPin: nil, paneID: pane.id, folder: RemoteFolderPrefill.folder(for: pane.activeTab))
        logger.notice("presented new remote terminal sheet for pane \(pane.id, privacy: .public)")
        return .presented
    }

    /// The Tab bar's +: Option-click opens the New Remote Terminal sheet while
    /// the gate is open; otherwise a local Tab, as a plain click. Nil when a
    /// local Tab was added (or the Pane is unknown).
    @discardableResult
    func addTabFromTabBarPlus(paneID: UUID, optionHeld: Bool) -> NewRemoteTerminalOutcome? {
        if optionHeld {
            switch presentNewRemoteTerminal(paneID: paneID) {
            case .presented:
                return .presented
            case .unavailable:
                NSSound.beep()
                return .unavailable
            case .gateClosed:
                break
            }
        }
        let source = locatePane(id: paneID)?.1.activeTab
        addTab(toPaneID: paneID, inheritingCWDFrom: source)
        return nil
    }

    private func remoteTargetPane(paneID: UUID?, in window: WindowRuntime? = nil) -> (WindowRuntime, PaneRuntime)? {
        if let paneID { return locatePane(id: paneID) }
        return (window ?? keyWindowOrFirstRegistered()).flatMap { window in
            window.selectedSession?.focusedTerminalPane.map { (window, $0) }
        }
    }

    /// Ends the terminal on its server (`terminate`); its exit then closes the
    /// Tab. A terminal the server no longer has closes the Tab at once.
    @discardableResult
    public func endRemoteTerminal(tabID: UUID) async -> Result<Void, GatewayCallError> {
        guard let bridge = remoteTabs().first(where: { $0.id == tabID })?.remoteBridge else {
            return .failure(.other("Not a remote Tab."))
        }
        let result = await bridge.endOnServer()
        if case .failure(.belfry(.http(404, _))) = result {
            closeTab(id: tabID)
            return .success(())
        }
        return result
    }

    public func retryRemoteTab(tabID: UUID) {
        remoteTabs().first { $0.id == tabID }?.remoteBridge?.retryNow()
    }

    /// Gives every remote Tab on one of `servers` that server's current
    /// short name; restored Tabs start with a placeholder.
    func refreshRemoteTabServerNames(_ servers: [RemoteServerRef]) {
        let names = Dictionary(servers.map { ($0.pin, $0.name) }, uniquingKeysWith: { first, _ in first })
        for tab in remoteTabs() {
            guard let model = tab.remote, let name = names[model.server.pin] else { continue }
            model.updateServerName(name)
        }
    }

    /// Restored remote Tabs follow the directory's names. Installed only
    /// when the launch restored one.
    func followRemoteServerNames() {
        remoteServerDirectory.onServersReplaced = { [weak self] servers in
            self?.refreshRemoteTabServerNames(servers)
        }
        refreshRemoteTabServerNames(remoteServerDirectory.servers)
    }

    /// Every open remote Tab, in every Window.
    public func remoteTabs() -> [TabRuntime] {
        windows.flatMap { window in
            window.sessions.flatMap { session in
                session.tree.allPanes.flatMap { pane in pane.tabs.filter(\.isRemote) }
            }
        }
    }
}
