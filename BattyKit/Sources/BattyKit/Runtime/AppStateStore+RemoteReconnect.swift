// AppStateStore+RemoteReconnect.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteReconnect")

/// Where a reattached remote terminal opens its Tab, by the first rule that
/// applies (docs/design/remote-reconnect-ui.md §6).
enum RemoteReconnectPlacement: Equatable {
    /// Its saved Project Tab is missing here or stopped: fill its place.
    /// `replacing` is the stopped Tab, nil when it is missing.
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
    /// Decides where a reattach of `terminalID` on `pin` opens. `listed` nil
    /// uses the registry's last listing. Writes nothing, never creates a
    /// Session or opens a Project. Nil when no terminal Pane exists.
    func remoteReconnectPlacement(pin: String, terminalID: String, listed: TerminalInfo? = nil, in window: WindowRuntime?) -> RemoteReconnectPlacement? {
        let info = listed ?? remoteTerminalRegistry.listed(pin: pin, terminalID: terminalID)
        let projectID = info?.labels[ProjectSlotRequest.projectLabel].flatMap(UUID.init(uuidString:))
        if let projectID {
            let sessions = sessionsPreferring(window)
            if let layout = projectStore.project(id: projectID)?.layout,
               let position = savedProjectTab(pin: pin, terminalID: terminalID, listed: info).flatMap({ layout.position(ofTab: $0.tabID) }),
               let session = sessions.first(where: { $0.projectID == projectID && $0.remoteHome?.server.pin == pin }),
               let placement = tabPlacement(in: session, pin: pin, projectID: projectID, layout: layout, position: position) {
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
    /// replaced in place. Call from user-event handlers.
    @discardableResult
    func reattachRemoteTerminal(on server: RemoteServerRef, terminalID: String, listed: TerminalInfo? = nil, request: RemoteTerminalRequest, in window: WindowRuntime?) -> TabRuntime? {
        guard remoteTerminalsEnabled,
              let placement = remoteReconnectPlacement(pin: server.pin, terminalID: terminalID, listed: listed, in: window) else { return nil }
        let savedTab = savedProjectTab(pin: server.pin, terminalID: terminalID, listed: listed)
        let spec = remoteTabSpecFactory(server, request)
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
            if let savedTab, location.session.projectID == savedTab.projectID,
               !location.session.tree.allPanes.flatMap(\.tabs).contains(where: { $0.projectTab == savedTab }) {
                tab.projectTab = savedTab
            }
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
        return reattachRemoteTerminal(on: server, terminalID: terminalID,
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

    /// The saved Project Tab a terminal belongs to: by this Mac's memory, else
    /// its tag, else its slot label while that can be trusted.
    private func savedProjectTab(pin: String, terminalID: String, listed: TerminalInfo?) -> ProjectTabRef? {
        guard let info = listed ?? remoteTerminalRegistry.listed(pin: pin, terminalID: terminalID),
              let projectID = info.labels[ProjectSlotRequest.projectLabel].flatMap(UUID.init(uuidString:)) else { return nil }
        if let id = remoteProjectTabMemory.tabID(pin: pin, terminalID: terminalID) ?? BelfryTerminalTags.tabID(in: info.tags) {
            return ProjectTabRef(projectID: projectID, tabID: id)
        }
        guard let project = projectStore.project(id: projectID),
              ProjectSlotRequest.positionIsSafe(createdAt: info.createdAt, layoutModifiedAt: project.modifiedAt),
              let slot = info.labels[ProjectSlotRequest.slotLabel].flatMap(ProjectSlotRequest.parseSlot), project.layout.hasTab(at: slot),
              let id = project.layout.panes[slot.pane].tabs[slot.tab].stableID else { return nil }
        return ProjectTabRef(projectID: projectID, tabID: id)
    }

    /// Rule 1 in `session`, for the Tab saved at `position`: nil when it is
    /// there and not stopped.
    private func tabPlacement(in session: SessionRuntime, pin: String, projectID: UUID, layout: ProjectLayout,
                              position: (pane: Int, tab: Int)) -> RemoteReconnectPlacement? {
        let saved = layout.panes[position.pane].tabs
        var sibling: PaneRuntime?
        for pane in session.tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs {
                // A Tab restored from before Tabs had ids goes by its terminal.
                let shown = tab.remote.flatMap { remote in
                    remote.terminalID.flatMap { savedProjectTab(pin: remote.server.pin, terminalID: $0, listed: nil) }
                }
                guard let ref = tab.projectTab ?? shown, ref.projectID == projectID else { continue }
                if ref.tabID == saved[position.tab].stableID {
                    if let remote = tab.remote, remote.server.pin == pin, case .stopped = remote.connection {
                        return .fillSlot(paneID: pane.id, replacing: tab.id)
                    }
                    return nil
                }
                if sibling == nil, saved.contains(where: { $0.stableID == ref.tabID }) { sibling = pane }
            }
        }
        guard let pane = sibling ?? session.focusedTerminalPane else { return nil }
        return .fillSlot(paneID: pane.id, replacing: nil)
    }
}
