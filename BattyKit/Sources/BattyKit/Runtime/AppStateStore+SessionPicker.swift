// AppStateStore+SessionPicker.swift

import Foundation

extension AppStateStore {
    /// Every Session of every Window as the Session picker of `window` lists
    /// it. `recency` is the order from when the picker opened, so the rows
    /// don't move under the user. The Tab titles are read only for a search:
    /// an agent changes its title several times a second.
    func sessionPickerRows(in window: WindowRuntime, recency: [UUID], includingTabs: Bool, homeDirectory: String = NSHomeDirectory()) -> [SessionPickerRow] {
        // `windows` isn't observed; this re-reads it when a Window closes.
        _ = closedWindowCount
        let all = [window] + windows.filter { $0 !== window }
        var rows: [UUID: SessionPickerRow] = [:]
        for owner in all {
            for session in owner.sessions {
                var row = Self.sessionPickerRow(for: session, includingTabs: includingTabs, homeDirectory: homeDirectory)
                row.windowTitle = owner === window ? nil : owner.selectedSession?.title
                row.isCurrent = owner === window && session.id == window.selectedSessionID
                rows[session.id] = row
            }
        }
        return SessionPicker.ordered(all.flatMap { $0.sessions.map(\.id) }, recency: recency, current: window.selectedSessionID)
            .compactMap { rows[$0] }
    }

    private static func sessionPickerRow(for session: SessionRuntime, includingTabs: Bool, homeDirectory: String) -> SessionPickerRow {
        let terminals = session.tree.allPanes.filter { $0.kind == .terminal }
        var row = SessionPickerRow(
            id: session.id,
            title: session.title,
            systemName: SessionRowIcon.systemName(
                projectSymbol: session.projectID != nil ? (session.projectSymbol ?? .default) : nil,
                customName: session.projectSymbolName,
                sessionSymbolName: session.sessionSymbolName),
            color: session.sessionColor,
            tabTitles: includingTabs ? terminals.flatMap(\.tabs).map { TabTitleFormatter.chipTitle(for: $0) } : [],
            unseenBellCount: session.unseenBellCount)
        if let tab = (session.focusedTerminalPane ?? terminals.first)?.activeTab {
            row.server = tab.remote?.server.name
            let folder = tab.workingDirectory ?? tab.remote?.metadata?.workingDirectory
            row.folder = folder.flatMap {
                $0.isEmpty ? nil : ProjectPickerModel.abbreviate(path: $0, homeDirectory: tab.isRemote ? tab.remote?.home ?? "" : homeDirectory)
            }
        } else if let home = session.remoteHome {
            row.server = home.server.name
            row.folder = home.folder.isEmpty ? nil : home.folder
        }
        return row
    }

    /// The user chose Session `id` in the picker of `window`: selects it,
    /// brings its Window forward when that is another one, and gives the
    /// keyboard to its focused Pane, also when it was selected already. Does
    /// nothing when the Session has closed. Event-origin only, like
    /// `activateWindow`.
    func switchToSession(id: UUID, from window: WindowRuntime) {
        guard let owner = windowOwning(sessionID: id), let index = owner.sessions.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = owner.selectedSessionID == id
        owner.selectSession(at: index)
        if wasSelected { owner.focusSelectedTerminal() }
        if owner !== window { activateWindow(owner) }
    }
}
