// AppStateStore+ProgramShow.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramShow")

/// `terminal.show`, `tab.new` and `session.new`: a program in a remote terminal shows other terminals of the same
/// server, without a question, as a local `pane split` opens at once. The program names only ids;
/// who controls each terminal comes from the server. It never takes control from anybody: a
/// terminal that somebody controls opens to watch, and so does one that needs a sign-in. `terminal.show`
/// brings the first one to the front.
/// `pane.close` closes again what `pane split`, `tab new` or `new` opened for it.
extension AppStateStore {
    /// For `terminal.show`, both lookups together: `batty` gives up a second later, and the user expects
    /// the terminal in about three.
    static let programShowLimit = Duration.milliseconds(2_500)

    private static func text(of answer: RemoteTerminalLookup.Answer, server: RemoteServerRef) -> String {
        answer == .refused ? "\(server.name) refused to say which terminals it has"
            : "it couldn't reach \(server.name) in time, so nothing was opened; try again"
    }

    /// The user closed or moved it during the lookup.
    private static let noPaneText = "that Pane is no longer there"
    /// A Session is only for a terminal that nobody else has, so that none is pulled into one.
    private static let notNewText = "that terminal isn't a new one that this terminal started"

    /// Where a program's own new terminal opens.
    enum ProgramTerminalPlace: Equatable {
        case pane(SplitDirection)
        case tab(isBackground: Bool)
        /// The last Session of the asking Tab's Window.
        case session
    }

    /// Opens what the request names, or says why not. The server is asked again right before it opens
    /// anything but the requesting terminal's own new one, so that what somebody took meanwhile
    /// opens to watch. `place` is for that own one; without it the request's placement holds.
    /// `comesForward`: the first one that is shown comes to the front, except where `place` was used, which is
    /// how `pane split` asks. `limit` holds for the whole request; without it each lookup has its own.
    /// Event-origin only.
    func showForProgram(
        _ show: ChannelTerminalShow, opening place: ProgramTerminalPlace?, requestID: UUID, at location: WindowRuntime.BellLocation,
        comesForward: Bool = false, limit: Duration? = nil, answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) {
        guard let remote = location.tab.remote else { return }
        let offers = remote.requestOffers
        let (tabID, server) = (location.tab.id, remote.server)
        let known = show.terminalIDs.compactMap { knownEntry($0, at: location) }
        if place == .session, !known.isEmpty { return answer(.outcome(.failed(Self.notNewText))) }
        if known.count == show.terminalIDs.count {
            return answer(.outcome(ProgramShowPlan.outcome(comesForward ? broughtForward(known, pin: server.pin, clock: offers.clock) : known)))
        }

        let deadline = limit.map { offers.clock.uptime + $0 }
        let left = { [clock = offers.clock] in deadline.map { max(.zero, $0 - clock.uptime) } ?? RemoteTerminalLookup.limit }
        /// Finds the Tab again: it may be in another Session by now. Nil when the request ended, or nothing may be answered.
        let stillAsking: @MainActor (AppStateStore, RemoteRequestOffers) -> WindowRuntime.BellLocation? = { store, offers in
            guard offers.isLookingUp(requestID) else { return nil }
            guard !store.isQuitting(), let location = store.controllingLocation(ofTab: tabID), location.tab.remote?.server.pin == server.pin
            else {
                _ = offers.endSplit(requestID)
                return nil
            }
            return location
        }
        let finish: @MainActor (RemoteRequestOffers, RemoteRequestOutcome) -> Void = { offers, outcome in
            if offers.endSplit(requestID) { answer(.outcome(outcome)) }
        }
        let isStarted = offers.beginSplit(requestID, answer: answer) {
            lookUp(show.terminalIDs, on: server, for: offers, limit: left()) { [weak self, weak offers] found in
                guard let self, let offers, let location = stillAsking(self, offers) else { return }
                guard case .found(let listing) = found else { return finish(offers, .failed(Self.text(of: found, server: server))) }
                let plan = showPlan(show, listing, on: server, at: location)
                guard plan.openCount > 0 else {
                    return finish(offers, ProgramShowPlan.outcome(comesForward ? broughtForward(plan.entries, pin: server.pin, clock: offers.clock) : plan.entries))
                }
                var comesForward = comesForward
                if let place, plan.entries.count == 1, case .open(let terminal, let access) = plan.entries[0].item,
                   isOwnNewTerminal(terminal, asking: location.tab) {
                    comesForward = false
                    if case .watch(let reason) = access, let why = reason.neverStartsText { return finish(offers, .failed(why)) }
                    // The creator is this Mac, which may control it.
                    if access == .type || access == .watch(.signIn) || place == .session {
                        guard let beside = programPlace(show.pane, forTab: show.placement == .tab, at: location) else { return finish(offers, .failed(Self.noPaneText)) }
                        return finish(offers, openProgramTerminal(terminal, access, place, beside: beside, for: location, clock: offers.clock))
                    }
                }
                if place == .session { return finish(offers, .failed(Self.notNewText)) }
                offers.lookUpAgain(requestID) {
                    self.lookUp(plan.openIDs, on: server, for: offers, limit: left()) { [weak self, weak offers] now in
                        guard let self, let offers, let location = stillAsking(self, offers) else { return }
                        guard case .found(let listing) = now else { return finish(offers, .failed(Self.text(of: now, server: server))) }
                        finish(offers, openForProgram(show, plan, now: listing, beside: location, comesForward: comesForward, clock: offers.clock))
                    }
                }
            }
        }
        if !isStarted { answer(.busy) }
    }

    /// Whether the terminal is one that the requesting terminal started for itself, as `pane split`
    /// and `tab new` do, and never controlled by anyone. All of it comes from the server's list, nothing
    /// from the request. One that this Mac may type in opens where a local one would, with the focus
    /// that a local one gets; any other opens without focus. Its command waits until somebody can type
    /// there, so one that this Mac could only ever watch isn't opened.
    private func isOwnNewTerminal(_ found: RemoteTerminalLookup.Found, asking: TabRuntime) -> Bool {
        let terminal = found.terminal
        guard let askingID = asking.remote?.terminalID else { return false }
        return Self.opener(of: terminal, asking: asking) == askingID
            && terminal.state == .running
            && terminal.controller == nil && terminal.controlledBy == nil
            && terminal.lastControlledAt == nil && terminal.lastControlledBy == nil
    }

    /// The requesting terminal, if it started this one with `pane split` or `tab new`, by the server's list.
    private static func opener(of terminal: TerminalInfo, asking: TabRuntime) -> String? {
        guard let askingID = asking.remote?.terminalID, terminal.parent == askingID, terminal.labels[ChannelPane.label] != nil else { return nil }
        return askingID
    }

    /// Belfry lets a terminal's programs start fewer (3 at once, 6 a minute). This holds also for
    /// a server that doesn't. Panes, Tabs and views count together.
    static let programSplitLimit = 10
    static let programSplitWindow = Duration.seconds(60)

    /// The seconds until the server may open `count` more, or nil when it may now.
    func programSplitWait(for count: Int, pin: String, clock: any SchedulingClock) -> Int? {
        let now = clock.uptime
        let recent = recentProgramSplits[pin, default: []].filter { now - $0 < Self.programSplitWindow }
        let over = recent.count + count - Self.programSplitLimit
        guard over > 0, !recent.isEmpty else { return nil }
        return Int(((Self.programSplitWindow - (now - recent[min(over, recent.count) - 1])) / .seconds(1)).rounded(.up))
    }

    func noteProgramSplits(_ count: Int, pin: String, clock: any SchedulingClock) {
        let now = clock.uptime
        recentProgramSplits[pin] = recentProgramSplits[pin, default: []].filter { now - $0 < Self.programSplitWindow }
            + Array(repeating: now, count: count)
    }

    static func tooManySplits(_ seconds: Int) -> RemoteRequestOutcome {
        .failed("too many new Panes and Tabs from this server; try again in \(seconds) s")
    }

    private func openProgramTerminal(
        _ found: RemoteTerminalLookup.Found, _ access: ShownAccess, _ place: ProgramTerminalPlace, beside: ProgramPlace, for location: WindowRuntime.BellLocation,
        clock: any SchedulingClock
    ) -> RemoteRequestOutcome {
        guard remoteTerminalsEnabled, let server = location.tab.remote?.server,
              let window = windows.first(where: { $0.locate(tabID: location.tab.id) != nil }) else { return .failed(nil) }
        if let seconds = programSplitWait(for: 1, pin: server.pin, clock: clock) { return Self.tooManySplits(seconds) }
        let terminal = found.terminal
        var spec = remoteTabSpecFactory(server, .attach(terminalID: terminal.id, role: access.role))
        (spec.isAgreed, spec.isAgreedToControl) = (true, access.leavesTakeControl)
        spec.knownDescription = terminal.description
        spec.knownFolder = terminal.workingDirectory
        spec.holdsAfterExit = terminal.labels[ChannelPane.label] == ChannelPane.Kind.command.rawValue
        spec.openedFor = Self.opener(of: terminal, asking: location.tab)
        spec = stampingRemoteControl(spec)
        let (pane, tab): (PaneRuntime, TabRuntime)
        var (sessionID, isFocused): (UUID?, Bool?)
        switch place {
        case .pane(let direction):
            tab = TabRuntime(remote: spec)
            guard let new = location.session.tree.splitPane(
                id: beside.pane.id, direction: direction, tabs: [tab], movesFocus: programMayTakeKeys(from: beside.pane, pin: server.pin, in: window),
                isSessionSelected: window.selectedSessionID == location.session.id && window.isWindowVisible) else { return .failed(nil) }
            pane = new
        // As `newTabForXPC`: the focused Pane, the Session in front and the key window stay.
        case .tab(let isBackground):
            pane = beside.pane
            let takesKeys = location.session.tree.focusedPaneID == pane.id
            guard let new = pane.addRemoteTab(spec, select: !isBackground && (!takesKeys || programMayTakeKeys(from: pane, pin: server.pin, in: window))) else { return .failed(nil) }
            tab = new
        case .session:
            tab = TabRuntime(remote: spec)
            let selects = programMayMoveFocus(server.pin, in: window) && admitsProgramFocus(pin: server.pin, clock: clock)
            let session = window.addSession(tab: tab, selects: selects)
            TerminalHostStore.shared.startTerminal(for: tab, windowID: window.id, seed: .sibling(tabID: location.tab.id))
            pane = session.focusedPaneAnyKind
            (sessionID, isFocused) = (session.id, selects)
            let event = WatchEventPayload(type: "session_created", sessionID: session.id, fromCli: true)
            AppEventWatcher.shared.send(eventType: event.type, payload: event)
        }
        wireRemoteTab(tab, spec: spec)
        noteProgramSplits(1, pin: server.pin, clock: clock)
        logger.notice("program terminal: tab=\(location.tab.id, privacy: .public) opened tab=\(tab.id, privacy: .public)")
        return ProgramShowPlan.outcome([.init(terminalID: terminal.id, item: .shown(
            .init(tabID: tab.id, paneID: pane.id, role: access.role, isNew: true, sessionID: sessionID, isFocused: isFocused)))])
    }

    /// Opens all that the plan says and the server still lists, or nothing when that is too many.
    /// None gets more than either look at the server allowed.
    private func openForProgram(
        _ show: ChannelTerminalShow, _ plan: ProgramShowPlan, now listing: RemoteTerminalLookup.Listing, beside location: WindowRuntime.BellLocation,
        comesForward: Bool, clock: any SchedulingClock
    ) -> RemoteRequestOutcome {
        guard let server = location.tab.remote?.server else { return .failed(nil) }
        var entries = plan.entries.map { entry in
            ProgramShowPlan.Entry(terminalID: entry.terminalID, item: ProgramShowPlan.recheck(
                entry.item, now: listing.found(entry.terminalID), shown: shownAlready(entry.terminalID, at: location),
                access: { programAccess(show.mode, $0, on: server) }))
        }
        var specs: [(index: Int, spec: RemoteTabSpec)] = []
        for (index, entry) in entries.enumerated() {
            guard case .open(let found, let access) = entry.item else { continue }
            var spec = remoteTabSpecFactory(server, .attach(terminalID: entry.terminalID, role: access.role))
            spec.isAgreedToControl = access.leavesTakeControl
            spec.knownDescription = found.terminal.description
            spec.knownFolder = found.terminal.workingDirectory
            spec.holdsAfterExit = found.terminal.labels[ChannelPane.label] == ChannelPane.Kind.command.rawValue
            spec.openedFor = Self.opener(of: found.terminal, asking: location.tab)
            specs.append((index, spec))
        }
        func outcome() -> RemoteRequestOutcome {
            ProgramShowPlan.outcome(comesForward ? broughtForward(entries, pin: server.pin, clock: clock) : entries)
        }
        guard !specs.isEmpty else { return outcome() }
        if let seconds = programSplitWait(for: specs.count, pin: server.pin, clock: clock) { return Self.tooManySplits(seconds) }
        guard let place = programPlace(show.pane, forTab: show.placement == .tab, at: location) else { return .failed(Self.noPaneText) }
        guard let opened = showRemoteTerminals(specs.map(\.spec), beside: place.tab.id, placement: show.placement, paneCount: plan.paneCount)
        else { return .failed(nil) }
        noteProgramSplits(specs.count, pin: server.pin, clock: clock)
        for ((index, _), new) in zip(specs, opened) {
            guard case .open(_, let access) = entries[index].item else { continue }
            logger.notice("program show: tab=\(location.tab.id, privacy: .public) opened tab=\(new.tab.id, privacy: .public) role=\(access.role.rawValue, privacy: .public)")
            entries[index] = .init(terminalID: entries[index].terminalID, item: .shown(
                .init(tabID: new.tab.id, paneID: new.pane.id, role: access.role, isNew: true)))
        }
        return outcome()
    }

    /// The entries with the first shown one in front, or with why it isn't.
    private func broughtForward(_ entries: [ProgramShowPlan.Entry], pin: String, clock: any SchedulingClock) -> [ProgramShowPlan.Entry] {
        var entries = entries
        for (index, entry) in entries.enumerated() {
            guard case .shown(var shown) = entry.item else { continue }
            shown.whyNotFocused = bringForwardForProgram(tabID: shown.tabID, pin: pin, clock: clock)
            shown.isFocused = shown.whyNotFocused == nil
            entries[index] = .init(terminalID: entry.terminalID, item: .shown(shown))
            break
        }
        return entries
    }

    /// Closes the Tab that shows the terminal, if the requesting Tab's terminal opened it, as a local
    /// `tab close --force` does; its Pane and Session go when they are empty. This Mac's own record
    /// decides, and the request only names the terminal. It looks in all windows, since the user may
    /// have moved the Tab. False for anything else, without saying what it is. It ends no terminal.
    /// Event-origin only.
    func closeProgramTerminal(_ terminalID: String, openedBy asking: TabRuntime) -> Bool {
        guard let askingID = asking.remote?.terminalID, let pin = asking.remote?.server.pin,
              let tab = remoteTabs().first(where: {
                  $0.openedFor == askingID && $0.remote?.terminalID == terminalID && $0.remote?.server.pin == pin
              })
        else { return false }
        // `batty` has ended its terminal by now, so Reconnect Last Remote Terminal has nothing to offer.
        remoteTabsClosingUnrecorded.insert(tab.id)
        defer { remoteTabsClosingUnrecorded.remove(tab.id) }
        guard case .closed = closeTabForXPC(id: tab.id, force: true) else { return false }
        logger.notice("program terminal: tab=\(asking.id, privacy: .public) closed tab=\(tab.id, privacy: .public)")
        return true
    }

    private func lookUp(
        _ terminalIDs: [String], on server: RemoteServerRef, for offers: RemoteRequestOffers, limit: Duration,
        finish: @escaping @MainActor (RemoteTerminalLookup.Answer) -> Void
    ) -> RemoteTerminalLookup {
        let lookup = RemoteTerminalLookup(terminalIDs: terminalIDs, server: server, calls: remoteCalls, clientName: belfryClientName,
                                          clock: offers.clock, limit: limit) { [weak self] answer in
            // The account it names decides whether typing needs a sign-in.
            if case .found(let listing) = answer { self?.remoteServerDirectory.noteAccess(pin: server.pin, access: listing.access) }
            finish(answer)
        }
        offers.latestLookup = lookup
        return lookup
    }

    /// The Tab of the requesting Tab's Session that shows the terminal. A program is never told of
    /// one in another Session, not even that there is one.
    private func shownAlready(_ terminalID: String, at location: WindowRuntime.BellLocation) -> ProgramShowPlan.Shown? {
        guard let pin = location.tab.remote?.server.pin else { return nil }
        for pane in location.session.tree.allPanes {
            for tab in pane.tabs {
                guard let remote = tab.remote, remote.server.pin == pin, remote.terminalID == terminalID,
                      remote.connection.isConnectedOrConnecting else { continue }
                let role = if case .live(let role) = remote.connection { role } else { tab.remoteBridge?.persistedRecord?.role ?? .observer }
                return .init(tabID: tab.id, paneID: pane.id, role: role)
            }
        }
        return nil
    }

    /// What is known of a terminal without asking the server.
    private func knownEntry(_ terminalID: String, at location: WindowRuntime.BellLocation) -> ProgramShowPlan.Entry? {
        shownAlready(terminalID, at: location).map { .init(terminalID: terminalID, item: .shown($0)) }
    }

    private func showPlan(
        _ show: ChannelTerminalShow, _ listing: RemoteTerminalLookup.Listing, on server: RemoteServerRef,
        at location: WindowRuntime.BellLocation
    ) -> ProgramShowPlan {
        let entries = show.terminalIDs.map { id -> ProgramShowPlan.Entry in
            if let known = knownEntry(id, at: location) { return known }
            let found = listing.found(id)
            if let refusal = ShowRefusal(found) { return .init(terminalID: id, item: .refused(refusal)) }
            guard let found else { return .init(terminalID: id, item: .refused(.notListed)) }
            return .init(terminalID: id, item: .open(found, programAccess(show.mode, found, on: server)))
        }
        let openCount = entries.count { if case .open = $0.item { true } else { false } }
        return ProgramShowPlan(entries: entries, paneCount: ProgramShowPlan.paneCount(
            terminals: openCount, askingRows: location.tab.terminal.surfaceSize.map { Int($0.rows) }))
    }

    /// What a Tab that nobody clicked for may do: type only where that takes control from nobody,
    /// also not from another Tab here, and needs no sign-in. The rules are those of its first attach
    /// (`RemoteTerminalBridge.probeRole`), so that the program is told what the Tab gets.
    private func programAccess(_ mode: ChannelTerminalShow.Mode, _ found: RemoteTerminalLookup.Found, on server: RemoteServerRef) -> ShownAccess {
        let (terminal, access) = (found.terminal, found.access)
        guard mode == .control else { return .watch(.asked) }
        guard access.permissions.contains(.controlOwn) else { return .watch(.notPermitted) }
        guard case .device(_, let creator) = terminal.creator, creator == access.deviceKeyHash else { return .watch(.notFromHere) }
        let isHeldHere = remoteInputOwner(pin: server.pin, terminalID: terminal.id) == .person
        // The server first: a Tab here that lost control while it reconnects still claims it.
        switch RemoteAttachRole.control(of: terminal, myKeyHash: access.deviceKeyHash, myClient: access.clientName) {
        case .held: return .watch(.otherDevice)
        case .otherProgram: return .watch(.otherProgram)
        // A stream without a name may be that Tab's or another program's.
        case .mine: if !isHeldHere { return .watch(.otherProgram) }
        case .free, .own: break
        }
        // An agent types through Batty without holding control, so the server can't say so. Take
        // Control in the new Tab takes over from it. Once a Tab here did, control is the user's.
        guard isHeldHere || RemoteAgentLabels.of(terminal) == nil else { return .watch(.agent) }
        guard found.keepsControlOfOthers else { return .watch(.noIfUncontrolled) }
        if isHeldHere { return .watch(.otherTab) }
        return remoteSignInNeeded(pin: server.pin) == nil ? .type : .watch(.signIn)
    }
}
