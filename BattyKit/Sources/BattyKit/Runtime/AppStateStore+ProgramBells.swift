// AppStateStore+ProgramBells.swift

import BattyChannelCore
import Foundation

/// `bell.list`, `bell.clear` and `bell.jump`: the Bell Feed's rows for the asking server's Tabs in the
/// asking Session. Of the Session's other rows only the number is told, and nothing of other Sessions.
extension AppStateStore {
    func programBellList(_ list: ChannelBellList, of session: SessionRuntime, pin: String) -> ChannelBellFeed {
        let format = Date.ISO8601FormatStyle()
        var others = 0
        var rows: [ChannelBellFeed.Row] = []
        let places = programBellPlaces(of: session, pin: pin)
        let name = channelName(of: session, pin: pin)
        for entry in bellFeed.entries where entry.sessionID == session.id && !(list.unreadOnly && entry.seen) {
            guard let place = places[entry.tabID] else {
                others += 1
                continue
            }
            let isGiven = entry.message == nil || isText(of: entry, from: pin)
            let text = isGiven ? entry.message.map(BellText.splitNotify) : nil
            let path = BellFeedEntry.pathLabel(
                sessionTitle: ChannelText.clip(name, to: ChannelLimits.sessionName), paneIndex: place.paneIndex,
                tabLabel: ChannelText.clip(Self.channelTitle(of: place.tab), to: ChannelLimits.tabTitle))
            rows.append(ChannelBellFeed.Row(
                id: entry.id, time: entry.timestamp.formatted(format), firstTime: entry.firstOccurrenceAt.formatted(format),
                paneID: place.paneID, tabID: entry.tabID, path: ChannelText.clean(path),
                title: Self.programBellText(text?.title, limit: ChannelLimits.notifyTitle),
                body: Self.programBellText(text?.body, limit: ChannelLimits.notifyBody),
                textWithheld: isGiven ? nil : true, source: entry.source.rawValue, repeatCount: entry.repeatCount, seen: entry.seen))
        }
        return ChannelBellFeed(entries: rows, sessionID: session.id, unreadOnly: list.unreadOnly, others: others)
    }

    func prepareProgramBellClear(_ clear: ChannelBellClear, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        let sessionID = location.session.id
        let unread = unreadProgramBells(at: location).filter { clear.tab == nil || $0.tabID == clear.tab }.map(\.id)
        let result = try? ChannelJSON(encoding: ChannelBellsCleared(marked: unread.count, sessionID: sessionID, tabID: clear.tab))
        guard !unread.isEmpty else { return .unchanged(result) }
        return .perform { [weak self] finish in
            unread.forEach { self?.markBellSeen(id: $0) }
            finish(.ok(result, message: nil))
        }
    }

    /// Goes to the newest unread row's Tab under the same rule as `tab.focus`, and marks that Tab's rows
    /// read, also while the user is in another app: the next `bell.jump` goes on to the next Tab.
    func prepareProgramBellJump(at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let row = unreadProgramBells(at: location).first else {
            return .unchanged(try? ChannelJSON(encoding: ChannelBellJump(jumped: false)))
        }
        let (rowID, tabID) = (row.id, row.tabID)
        let sessionID = location.session.id
        let result: @MainActor (AppStateStore) -> RemoteRequestOutcome = { store in
            for entry in store.bellFeed.entries where entry.tabID == tabID && !entry.seen { store.markBellSeen(id: entry.id) }
            let paneID = store.window(holdingTab: tabID)?.locate(tabID: tabID)?.pane.id
            return .ok(try? ChannelJSON(encoding: ChannelBellJump(jumped: true, id: rowID, sessionID: sessionID, paneID: paneID, tabID: tabID)), message: nil)
        }
        switch prepareProgramFocus(.tab(tabID.uuidString), at: location) {
        case .perform(let move):
            return .perform { [weak self] finish in
                move { outcome in
                    guard let self, case .ok = outcome else { return finish(outcome) }
                    finish(result(self))
                }
            }
        case .unchanged:
            return .perform { [weak self] finish in finish(self.map(result) ?? .failed(nil)) }
        case let refused: return refused
        }
    }

    /// Call for each row that a request of the server with `pin` wrote, whose text that server knows.
    func noteProgramBell(_ id: UUID, from pin: String) {
        let kept = Set(bellFeed.entries.map(\.id))
        programBellPins = programBellPins.filter { kept.contains($0.key) }
        programBellPins[id] = pin
    }

    /// What a terminal prints comes from its server. A program on this Mac can ring for that Tab too,
    /// and Batty itself writes who took control; neither text is told.
    private func isText(of entry: BellFeedEntry, from pin: String) -> Bool {
        switch entry.source {
        case .bell, .osc: true
        case .cli: programBellPins[entry.id] == pin
        case .remote, .system: false
        }
    }

    private struct ProgramBellPlace {
        let paneID: UUID
        let paneIndex: Int
        let tab: TabRuntime
    }

    private func programBellPlaces(of session: SessionRuntime, pin: String) -> [UUID: ProgramBellPlace] {
        var places: [UUID: ProgramBellPlace] = [:]
        for (index, pane) in session.tree.allPanes.enumerated() {
            for tab in Self.visibleTabs(in: pane, pin: pin) { places[tab.id] = ProgramBellPlace(paneID: pane.id, paneIndex: index + 1, tab: tab) }
        }
        return places
    }

    /// Newest first, as `bell.list` gives them.
    private func unreadProgramBells(at location: WindowRuntime.BellLocation) -> [BellFeedEntry] {
        guard let pin = location.tab.remote?.server.pin else { return [] }
        let places = programBellPlaces(of: location.session, pin: pin)
        return bellFeed.entries.filter { !$0.seen && $0.sessionID == location.session.id && places[$0.tabID] != nil }
    }

    private static func programBellText(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let cleaned = ChannelText.clip(ChannelText.clean(text), to: limit)
        return cleaned.isEmpty ? nil : cleaned
    }
}
