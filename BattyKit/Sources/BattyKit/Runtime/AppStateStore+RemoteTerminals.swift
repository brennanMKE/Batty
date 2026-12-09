// AppStateStore+RemoteTerminals.swift

import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteTerminals")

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
        let target: (WindowRuntime, PaneRuntime)?
        if let paneID {
            target = windows.lazy.compactMap { window in
                window.sessions.lazy.compactMap { $0.tree.allPanes.first { $0.id == paneID } }.first.map { (window, $0) }
            }.first
        } else {
            target = keyWindowOrFirstRegistered().flatMap { window in
                window.selectedSession?.focusedTerminalPane.map { (window, $0) }
            }
        }
        guard let (window, pane) = target, pane.kind == .terminal else { return nil }
        window.focusPane(id: pane.id)
        guard let tab = pane.addRemoteTab(spec) else { return nil }
        logger.notice("opened remote tab \(tab.id, privacy: .public) on \(spec.server.logLabel, privacy: .public)")
        return tab
    }

    /// Ends the terminal on its server (`terminate`); its exit then closes the
    /// Tab. A terminal the server no longer has closes the Tab at once.
    @discardableResult
    public func closeRemoteSession(tabID: UUID) async -> Result<Void, GatewayCallError> {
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
