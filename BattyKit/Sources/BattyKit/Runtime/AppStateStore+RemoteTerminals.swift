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
        logger.notice("opened remote tab \(tab.id, privacy: .public) on \(spec.server.logLabel, privacy: .public)")
        return tab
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

    /// Every open remote Tab, in every Window.
    public func remoteTabs() -> [TabRuntime] {
        windows.flatMap { window in
            window.sessions.flatMap { session in
                session.tree.allPanes.flatMap { pane in pane.tabs.filter(\.isRemote) }
            }
        }
    }
}
