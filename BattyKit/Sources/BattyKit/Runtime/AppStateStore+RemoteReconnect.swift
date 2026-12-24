// AppStateStore+RemoteReconnect.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteReconnect")

/// Where a reattached remote terminal opens its Tab, by the first rule that
/// applies (docs/design/remote-reconnect-ui.md §6).
enum RemoteReconnectPlacement: Equatable {
    /// Its Project slot's Tab is missing or stopped: fill the slot.
    /// `replacing` is the stopped slot Tab, nil when the slot is missing.
    case fillSlot(paneID: UUID, replacing: UUID?)
    /// Its Project has a Session here: that Session's focused terminal Pane.
    case projectSession(paneID: UUID)
    /// The Pane a Tab here last showed it in, which still exists.
    case rememberedPane(paneID: UUID)
    case focusedPane(paneID: UUID)

    var paneID: UUID {
        switch self {
        case .fillSlot(let id, _), .projectSession(let id), .rememberedPane(let id), .focusedPane(let id): id
        }
    }

    var ruleName: String {
        switch self {
        case .fillSlot: "fill-slot"
        case .projectSession: "project-session"
        case .rememberedPane: "remembered-pane"
        case .focusedPane: "focused-pane"
        }
    }
}

extension AppStateStore {
    /// Decides where a reattach of `terminalID` on `pin` opens. `labels` nil
    /// uses the registry's last listing. Writes nothing, never creates a
    /// Session or opens a Project. Nil when no terminal Pane exists.
    func remoteReconnectPlacement(pin: String, terminalID: String, labels: [String: String]?, in window: WindowRuntime?) -> RemoteReconnectPlacement? {
        let labels = labels ?? remoteTerminalRegistry.placementLabels(pin: pin, terminalID: terminalID) ?? [:]
        let projectID = labels[ProjectSlotRequest.projectLabel].flatMap(UUID.init(uuidString:))
        if let projectID {
            let sessions = sessionsPreferring(window)
            if let slot = labels[ProjectSlotRequest.slotLabel], let parsed = ProjectSlotRequest.parseSlot(slot),
               let session = sessions.first(where: { $0.projectID == projectID && $0.remoteHome?.server.pin == pin }),
               let placement = slotPlacement(in: session, pin: pin, projectID: projectID, slot: slot, paneIndex: parsed.pane) {
                return placement
            }
            if let session = sessions.first(where: { $0.projectID == projectID }), let pane = session.focusedTerminalPane {
                return .projectSession(paneID: pane.id)
            }
        }
        if let remembered = remoteTerminalRegistry.lastPaneID(pin: pin, terminalID: terminalID),
           let (_, pane) = locatePane(id: remembered), pane.kind == .terminal {
            return .rememberedPane(paneID: pane.id)
        }
        if let (_, pane) = remoteTargetPane(paneID: nil, in: window), pane.kind == .terminal {
            return .focusedPane(paneID: pane.id)
        }
        return nil
    }

    /// Reattaches a remote terminal in the Pane `remoteReconnectPlacement`
    /// picks, and selects its Session and Tab. A stopped slot Tab is
    /// replaced in place. `isAgreed`: the user chose this terminal, which a
    /// program in one of ours started, for this Tab. Call from user-event handlers.
    @discardableResult
    func reattachRemoteTerminal(on server: RemoteServerRef, terminalID: String, labels: [String: String]?, request: RemoteTerminalRequest, isAgreed: Bool = false, in window: WindowRuntime?) -> TabRuntime? {
        guard remoteTerminalsEnabled,
              let placement = remoteReconnectPlacement(pin: server.pin, terminalID: terminalID, labels: labels, in: window) else { return nil }
        var spec = remoteTabSpecFactory(server, request)
        spec.isAgreed = isAgreed
        let tab: TabRuntime?
        if case .fillSlot(let paneID, let replacing?) = placement,
           let (_, pane) = locatePane(id: paneID), let index = pane.tabs.firstIndex(where: { $0.id == replacing }) {
            // Add first, close second, so the Pane never empties and collapses.
            tab = openRemoteTerminal(spec, inPaneID: paneID, at: index)
            if tab != nil { closeTabUnrecorded(id: replacing) }
        } else {
            tab = openRemoteTerminal(spec, inPaneID: placement.paneID)
        }
        guard let tab else { return nil }
        if let (owner, location) = windows.lazy.compactMap({ w in w.locate(tabID: tab.id).map { (w, $0) } }).first {
            owner.jumpToTab(sessionID: location.session.id, tabID: tab.id)
        }
        logger.notice("reattached remote tab \(tab.id, privacy: .public) by \(placement.ruleName, privacy: .public) on \(server.logLabel, privacy: .public)")
        return tab
    }

    /// What Reconnect Last Remote Terminal would reopen: the last remote
    /// Tab closed in this launch, else the newest disconnected terminal on
    /// any server, so it works after a relaunch. Read-only: the menu and the
    /// Command Palette call it for their enabled state.
    func reconnectLastTarget() -> ClosedRemoteTab? {
        guard remoteMenuState().isVisible else { return nil }
        if let lastClosedRemoteTab { return lastClosedRemoteTab }
        guard let newest = remoteTerminalRegistry.disconnectedNewestFirst().first else { return nil }
        return ClosedRemoteTab(server: newest.server, terminalID: newest.terminal.id, role: .controller)
    }

    /// Reopens `reconnectLastTarget()` where it belongs, as a restore, so the
    /// bridge asks the server first: a controller reopen observes while
    /// another client or another Tab here holds control, and a terminal that
    /// ended meanwhile shows as ended. Nil when there is nothing to reopen.
    /// Call from user-event handlers.
    @discardableResult
    func reconnectLastRemoteTerminal(in window: WindowRuntime) -> TabRuntime? {
        guard let target = reconnectLastTarget() else { return nil }
        let fromClosed = target == lastClosedRemoteTab
        guard let tab = reconnectRemoteTerminal(server: target.server, terminalID: target.terminalID, role: target.role, in: window) else { return nil }
        if fromClosed { lastClosedRemoteTab = nil }
        logger.notice("reconnect last remote terminal from \(fromClosed ? "closed" : "disconnected", privacy: .public): tab \(tab.id, privacy: .public) as \(target.role.rawValue, privacy: .public) on \(target.server.logLabel, privacy: .public)")
        return tab
    }

    /// Selects the Tab here that already shows `terminalID`, else reattaches
    /// it as a restore in `role`, so a listing that is up to a minute old
    /// never takes control from a client that took it meanwhile. Call from
    /// user-event handlers.
    @discardableResult
    func reconnectRemoteTerminal(server: RemoteServerRef, terminalID: String, role: TerminalRole, in window: WindowRuntime?) -> TabRuntime? {
        if let open = remoteTabs().first(where: { $0.remote?.terminalID == terminalID && $0.remote?.server.pin == server.pin }) {
            if let (owner, location) = windows.lazy.compactMap({ w in w.locate(tabID: open.id).map { (w, $0) } }).first {
                owner.jumpToTab(sessionID: location.session.id, tabID: open.id)
            }
            return open
        }
        return reattachRemoteTerminal(on: server, terminalID: terminalID, labels: nil,
                                      request: .restore(terminalID: terminalID, savedRole: role), in: window)
    }

    /// The Command Palette's Reconnect entries: every disconnected terminal,
    /// newest first. Read-only.
    func remotePaletteReconnects() -> [RemotePaletteReconnect] {
        remoteTerminalRegistry.disconnectedNewestFirst().map { listed in
            RemotePaletteReconnect(server: listed.server, terminalID: listed.terminal.id, name: RemoteTerminalRegistry.name(of: listed.terminal))
        }
    }

    private func sessionsPreferring(_ window: WindowRuntime?) -> [SessionRuntime] {
        let first = window.map(\.sessions) ?? []
        let rest = windows.filter { $0 !== window }.flatMap(\.sessions)
        return first + rest
    }

    /// Rule 1 in `session`: nil when the slot's Tab is there and not stopped.
    private func slotPlacement(in session: SessionRuntime, pin: String, projectID: UUID, slot: String, paneIndex: Int) -> RemoteReconnectPlacement? {
        var sibling: PaneRuntime?
        for pane in session.tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs {
                guard let remote = tab.remote, remote.server.pin == pin,
                      let tabSlot = slotLabel(of: tab, pin: pin, projectID: projectID) else { continue }
                if tabSlot == slot {
                    if case .stopped = remote.connection { return .fillSlot(paneID: pane.id, replacing: tab.id) }
                    return nil
                }
                if sibling == nil, ProjectSlotRequest.parseSlot(tabSlot)?.pane == paneIndex { sibling = pane }
            }
        }
        guard let pane = sibling ?? session.focusedTerminalPane else { return nil }
        return .fillSlot(paneID: pane.id, replacing: nil)
    }

    private func slotLabel(of tab: TabRuntime, pin: String, projectID: UUID) -> String? {
        if let slot = tab.remoteBridge?.projectSlot?.labels[ProjectSlotRequest.slotLabel] { return slot }
        guard let terminalID = tab.remote?.terminalID,
              let labels = remoteTerminalRegistry.placementLabels(pin: pin, terminalID: terminalID),
              labels[ProjectSlotRequest.projectLabel].flatMap(UUID.init(uuidString:)) == projectID else { return nil }
        return labels[ProjectSlotRequest.slotLabel]
    }
}
