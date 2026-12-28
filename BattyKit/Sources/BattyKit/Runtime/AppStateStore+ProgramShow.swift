// AppStateStore+ProgramShow.swift

import BattyChannelCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramShow")

/// `terminal.show` and `tab.new`: a program in a remote terminal shows other terminals of the same
/// server, without a question, as a local `pane split` opens at once. The program names only ids;
/// who controls each terminal comes from the server. It never takes control from anybody: a
/// terminal that somebody controls opens to watch, and so does one that needs a sign-in.
/// `pane.close` closes again what `pane split` or `tab new` opened for it.
extension AppStateStore {
    private static let noAnswerText = "couldn't ask the server about it"

    /// What one request leaves behind until it ends.
    @MainActor
    private final class Attempt {
        var release: UUID?
        var lookup: RemoteTerminalLookup?
        var bellID: UUID?
    }

    /// Where a program's own new terminal opens without a question.
    enum ProgramTerminalPlace: Equatable {
        case pane(SplitDirection)
        case tab(isBackground: Bool)
    }

    /// Opens what the request names, or says why not. The server is asked again right before it opens
    /// anything but the requesting terminal's own new one, so that what somebody took meanwhile
    /// opens to watch. `place` is for that own one; without it the request's placement holds.
    /// Event-origin only.
    func showForProgram(
        _ show: ChannelTerminalShow, opening place: ProgramTerminalPlace?, requestID: UUID, at location: WindowRuntime.BellLocation,
        answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) {
        guard let remote = location.tab.remote else { return }
        let offers = remote.requestOffers
        let (tabID, server) = (location.tab.id, remote.server)
        let known = show.terminalIDs.compactMap { knownEntry($0, declined: [], at: location) }
        if known.count == show.terminalIDs.count { return answer(.outcome(ProgramShowPlan.outcome(known))) }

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
            lookUp(show.terminalIDs, on: server, for: offers) { [weak self, weak offers] found in
                guard let self, let offers, let location = stillAsking(self, offers) else { return }
                guard case .found(let listing) = found else { return finish(offers, .failed(Self.noAnswerText)) }
                let plan = showPlan(show, listing, on: server, declined: [], at: location, access: programAccess)
                guard plan.openCount > 0 else { return finish(offers, ProgramShowPlan.outcome(plan.entries)) }
                if let place, plan.entries.count == 1, case .open(let terminal, let access) = plan.entries[0].item,
                   isOwnNewTerminal(terminal, asking: location.tab) {
                    if case .watch(let reason) = access, let why = reason.neverStartsText { return finish(offers, .failed(why)) }
                    // The creator is this Mac, which may control it.
                    if access == .type || access == .watch(.signIn) {
                        return finish(offers, openProgramTerminal(terminal, access, place, beside: location, clock: offers.clock))
                    }
                }
                offers.lookUpAgain(requestID) {
                    self.lookUp(plan.openIDs, on: server, for: offers) { [weak self, weak offers] now in
                        guard let self, let offers, let location = stillAsking(self, offers) else { return }
                        guard case .found(let listing) = now else { return finish(offers, .failed(Self.noAnswerText)) }
                        finish(offers, openForProgram(show, plan, now: listing, beside: location, clock: offers.clock))
                    }
                }
            }
        }
        if !isStarted { answer(.busy) }
    }

    /// What a Tab that nobody clicked for may do: type only where that takes control from nobody,
    /// also not from another Tab here, and needs no sign-in.
    private func programAccess(_ mode: ChannelTerminalShow.Mode, _ found: RemoteTerminalLookup.Found, on server: RemoteServerRef) -> ShownAccess {
        switch shownAccess(mode, found, on: server) {
        case .typeMovingControl: .watch(.otherTab)
        case .type where remoteSignInNeeded(pin: server.pin) != nil: .watch(.signIn)
        case let access: access
        }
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
    /// a server that doesn't. Panes and Tabs count together.
    static let programSplitLimit = 10
    static let programSplitWindow = Duration.seconds(60)

    /// The seconds until the server may open `count` more, or nil when it may now.
    private func programSplitWait(for count: Int, pin: String, clock: any SchedulingClock) -> Int? {
        let now = clock.uptime
        let recent = recentProgramSplits[pin, default: []].filter { now - $0 < Self.programSplitWindow }
        let over = recent.count + count - Self.programSplitLimit
        guard over > 0, !recent.isEmpty else { return nil }
        return Int(((Self.programSplitWindow - (now - recent[min(over, recent.count) - 1])) / .seconds(1)).rounded(.up))
    }

    private func noteProgramSplits(_ count: Int, pin: String, clock: any SchedulingClock) {
        let now = clock.uptime
        recentProgramSplits[pin] = recentProgramSplits[pin, default: []].filter { now - $0 < Self.programSplitWindow }
            + Array(repeating: now, count: count)
    }

    private static func tooManySplits(_ seconds: Int) -> RemoteRequestOutcome {
        .failed("too many new Panes and Tabs from this server; try again in \(seconds) s")
    }

    private func openProgramTerminal(
        _ found: RemoteTerminalLookup.Found, _ access: ShownAccess, _ place: ProgramTerminalPlace, beside location: WindowRuntime.BellLocation,
        clock: any SchedulingClock
    ) -> RemoteRequestOutcome {
        guard remoteTerminalsEnabled, let server = location.tab.remote?.server,
              let window = windows.first(where: { $0.locate(tabID: location.tab.id) != nil }) else { return .failed(nil) }
        if let seconds = programSplitWait(for: 1, pin: server.pin, clock: clock) { return Self.tooManySplits(seconds) }
        let terminal = found.terminal
        var spec = remoteTabSpecFactory(server, .attach(terminalID: terminal.id, role: access.role))
        (spec.isAgreed, spec.isAgreedToControl) = (true, true)
        spec.knownDescription = terminal.description
        spec.knownFolder = terminal.workingDirectory
        spec.holdsAfterExit = terminal.labels[ChannelPane.label] == ChannelPane.Kind.command.rawValue
        spec.openedFor = Self.opener(of: terminal, asking: location.tab)
        spec = stampingRemoteControl(spec)
        let (pane, tab): (PaneRuntime, TabRuntime)
        switch place {
        case .pane(let direction):
            tab = TabRuntime(remote: spec)
            guard let new = location.session.tree.splitPane(
                id: location.pane.id, direction: direction, tabs: [tab],
                isSessionSelected: window.selectedSessionID == location.session.id && window.isWindowVisible) else { return .failed(nil) }
            pane = new
        // As `newTabForXPC`: the focused Pane, the Session in front and the key window stay.
        case .tab(let isBackground):
            pane = location.pane
            guard let new = pane.addRemoteTab(spec, select: !isBackground) else { return .failed(nil) }
            tab = new
        }
        wireRemoteTab(tab, spec: spec)
        noteProgramSplits(1, pin: server.pin, clock: clock)
        logger.notice("program terminal: tab=\(location.tab.id, privacy: .public) opened tab=\(tab.id, privacy: .public)")
        return ProgramShowPlan.outcome([.init(terminalID: terminal.id, item: .shown(
            .init(tabID: tab.id, paneID: pane.id, role: access.role, isNew: true)))])
    }

    /// Opens all that the plan says and the server still lists, or nothing when that is too many.
    /// None gets more than either look at the server allowed.
    private func openForProgram(
        _ show: ChannelTerminalShow, _ plan: ProgramShowPlan, now listing: RemoteTerminalLookup.Listing, beside location: WindowRuntime.BellLocation,
        clock: any SchedulingClock
    ) -> RemoteRequestOutcome {
        guard let server = location.tab.remote?.server else { return .failed(nil) }
        var entries = plan.entries.map { entry in
            ProgramShowPlan.Entry(terminalID: entry.terminalID, item: ProgramShowPlan.onAllow(
                entry.item, now: listing.found(entry.terminalID), shown: shownAlready(entry.terminalID, at: location),
                access: { programAccess(show.mode, $0, on: server) }))
        }
        var specs: [(index: Int, spec: RemoteTabSpec)] = []
        for (index, entry) in entries.enumerated() {
            guard case .open(let found, let access) = entry.item else { continue }
            var spec = remoteTabSpecFactory(server, .attach(terminalID: entry.terminalID, role: access.role))
            spec.isAgreedToControl = access.leavesTakeControl
            spec.knownDescription = found.terminal.description
            spec.openedFor = Self.opener(of: found.terminal, asking: location.tab)
            specs.append((index, spec))
        }
        guard !specs.isEmpty else { return ProgramShowPlan.outcome(entries) }
        if let seconds = programSplitWait(for: specs.count, pin: server.pin, clock: clock) { return Self.tooManySplits(seconds) }
        guard let opened = showRemoteTerminals(specs.map(\.spec), beside: location.tab.id, placement: show.placement, paneCount: plan.paneCount)
        else { return .failed(nil) }
        noteProgramSplits(specs.count, pin: server.pin, clock: clock)
        for ((index, _), new) in zip(specs, opened) {
            guard case .open(_, let access) = entries[index].item else { continue }
            logger.notice("program show: tab=\(location.tab.id, privacy: .public) opened tab=\(new.tab.id, privacy: .public) role=\(access.role.rawValue, privacy: .public)")
            entries[index] = .init(terminalID: entries[index].terminalID, item: .shown(
                .init(tabID: new.tab.id, paneID: new.pane.id, role: access.role, isNew: true)))
        }
        return ProgramShowPlan.outcome(entries)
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

    // MARK: - The question

    // No request leads here any more. Only tests call `askTheUser`, until the code of the questions
    // is removed.

    /// Asks the server, then the user. The Tab's place for a request is taken before the lookup, so
    /// a second request is `busy`, and whatever ends a question ends the lookup too. Event-origin only.
    func askTheUser(
        _ show: ChannelTerminalShow, requestID: UUID, requester: String?, at location: WindowRuntime.BellLocation,
        answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) {
        guard let remote = location.tab.remote else { return }
        let offers = remote.requestOffers
        let (tabID, server) = (location.tab.id, remote.server)
        if let refusal = offers.refusalToAsk { return answer(refusal) }
        // Before the lookup, so that nothing is learned from the answer.
        let declined = Set(show.terminalIDs.filter(offers.wasShowDeclined))
        guard !offers.isShowPaused, declined.count < show.terminalIDs.count else { return answer(.outcome(.declined)) }
        let known = show.terminalIDs.compactMap { knownEntry($0, declined: declined, at: location) }
        if known.count == show.terminalIDs.count { return answer(.outcome(ProgramShowPlan.outcome(known))) }

        let attempt = Attempt()
        let reservation = offers.reserve(requestID: requestID, onEnd: { [weak self, weak remote] in
            if let release = attempt.release { TerminalHostStore.shared.removeReleaseObserver(release) }
            attempt.lookup?.cancel()
            if let bellID = attempt.bellID { self?.markBellSeen(id: bellID) }
            remote?.hideRequestNotice()
        }, answer: answer)
        guard let reservation else { return answer(.busy) }
        // Every way of closing a Tab releases its terminal view.
        attempt.release = TerminalHostStore.shared.addReleaseObserver(forTabID: tabID) { [weak offers] in
            offers?.withdraw()
            // `onEnd` won't come if the Tab goes while its terminals are opened.
            if let release = attempt.release { TerminalHostStore.shared.removeReleaseObserver(release) }
        }
        let ask: @MainActor (RemoteTerminalLookup.Answer) -> Void = { [weak self, weak offers] found in
            guard let self, let offers else { return }
            // Finds the Tab again: it may be in another Session by now.
            guard !isQuitting(), let location = controllingLocation(ofTab: tabID),
                  let remote = location.tab.remote, remote.server.pin == server.pin
            else { return offers.finish(reservation, nil) }
            guard case .found(let listing) = found else { return offers.finish(reservation, .outcome(.failed(Self.noAnswerText))) }
            let plan = showPlan(show, listing, on: server, declined: declined, at: location, access: shownAccess)
            guard plan.openCount > 0 else { return offers.finish(reservation, .outcome(ProgramShowPlan.outcome(plan.entries))) }
            let change = showing(show, plan, from: location)
            guard offers.ask(
                reservation, serverName: remote.server.name, requester: requester, change: change,
                prepare: { [weak self] in
                    guard let self, let location = controllingLocation(ofTab: tabID), location.tab.remote?.server.pin == server.pin
                    else { return .gone(nil) }
                    if let shown = openedByHand(plan, at: location) { return .done(ProgramShowPlan.result(shown)) }
                    return .change(change)
                })
            else { return }
            logger.info("program show: tab=\(tabID, privacy: .public) offered=\(plan.openCount, privacy: .public) of=\(plan.entries.count, privacy: .public)")
            remote.requestArrived(isShowing: isShowing(location))
            guard offers.mayRing else { return }
            let message = plan.openCount == 1
                ? String(localized: "A program on \(remote.server.name) asks to show another terminal")
                : String(localized: "A program on \(remote.server.name) asks to show \(plan.openCount) terminals")
            attempt.bellID = recordProgramQuestion(tabID: tabID, message: message)
            if attempt.bellID != nil { offers.noteRang() }
        }
        attempt.lookup = lookUp(show.terminalIDs, on: server, for: offers, finish: ask)
    }

    private func lookUp(
        _ terminalIDs: [String], on server: RemoteServerRef, for offers: RemoteRequestOffers,
        finish: @escaping @MainActor (RemoteTerminalLookup.Answer) -> Void
    ) -> RemoteTerminalLookup {
        let lookup = RemoteTerminalLookup(terminalIDs: terminalIDs, server: server, calls: remoteCalls, clientName: belfryClientName,
                                          clock: offers.clock) { [weak self] answer in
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
                return .init(tabID: tab.id, paneID: pane.id, role: role, title: TabTitleFormatter.chipTitle(for: tab))
            }
        }
        return nil
    }

    /// What is known of a terminal without asking the server.
    private func knownEntry(_ terminalID: String, declined: Set<String>, at location: WindowRuntime.BellLocation) -> ProgramShowPlan.Entry? {
        if declined.contains(terminalID) { return .init(terminalID: terminalID, item: .refused(.declined)) }
        return shownAlready(terminalID, at: location).map { .init(terminalID: terminalID, item: .shown($0)) }
    }

    private func showPlan(
        _ show: ChannelTerminalShow, _ listing: RemoteTerminalLookup.Listing, on server: RemoteServerRef, declined: Set<String>,
        at location: WindowRuntime.BellLocation, access: (ChannelTerminalShow.Mode, RemoteTerminalLookup.Found, RemoteServerRef) -> ShownAccess
    ) -> ProgramShowPlan {
        let entries = show.terminalIDs.map { id -> ProgramShowPlan.Entry in
            if let known = knownEntry(id, declined: declined, at: location) { return known }
            let found = listing.found(id)
            if let refusal = ShowRefusal(found) { return .init(terminalID: id, item: .refused(refusal)) }
            guard let found else { return .init(terminalID: id, item: .refused(.notListed)) }
            return .init(terminalID: id, item: .open(found, access(show.mode, found, server)))
        }
        let openCount = entries.count { if case .open = $0.item { true } else { false } }
        var plan = ProgramShowPlan(entries: entries, paneCount: ProgramShowPlan.paneCount(
            terminals: openCount, askingRows: location.tab.terminal.surfaceSize.map { Int($0.rows) }))
        plan.needsSignIn = remoteSignInNeeded(pin: server.pin) != nil
        return plan
    }

    /// The entries as they are now, when the user opened all that Allow would open.
    private func openedByHand(_ plan: ProgramShowPlan, at location: WindowRuntime.BellLocation) -> [ProgramShowPlan.Entry]? {
        guard plan.openIDs.allSatisfy({ shownAlready($0, at: location) != nil }) else { return nil }
        return plan.entries.map { entry in
            .init(terminalID: entry.terminalID,
                  item: ProgramShowPlan.onAllow(entry.item, now: nil, shown: shownAlready(entry.terminalID, at: location), access: { _ in .watch(.asked) }))
        }
    }

    /// Whether the new Tab may type, by the rules its first attach follows
    /// (`RemoteTerminalBridge.probeRole`), so that the question promises no more than it gets. A
    /// sign-in that typing needs is asked for after Allow, so it isn't a reason here.
    private func shownAccess(_ mode: ChannelTerminalShow.Mode, _ found: RemoteTerminalLookup.Found, on server: RemoteServerRef) -> ShownAccess {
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
        return isHeldHere ? .typeMovingControl : .type
    }

    private func showing(_ show: ChannelTerminalShow, _ plan: ProgramShowPlan, from location: WindowRuntime.BellLocation) -> PreparedProgramChange {
        let (tabID, remote) = (location.tab.id, location.tab.remote)
        let question = plan.question(show, server: remote?.server.name ?? "", sessionID: location.session.id, asking: remote?.terminalID, home: remote?.home)
        return PreparedProgramChange(question: question) { [weak self] finish in
            guard let self, let remote else { return finish(.failed(nil)) }
            let open: @MainActor (AppStateStore) -> Void = { store in
                _ = store.lookUp(plan.openIDs, on: remote.server, for: remote.requestOffers) { [weak store] now in
                    finish(store?.openShown(show, plan, now: now, beside: tabID, on: remote.server) ?? .failed(nil))
                }
            }
            // As Take Control does. Also when the last sign-in got too old only while the question was up.
            guard plan.opensToType, remoteSignInNeeded(pin: remote.server.pin) != nil else { return open(self) }
            remoteSignInTask = Task { [weak self] in
                let isSignedIn = await self?.ensureRecentSignIn(server: remote.server) ?? false
                guard let self else {
                    finish(.failed(nil))
                    return false
                }
                // Without the sign-in they open to watch.
                open(self)
                return isSignedIn
            }
        }
    }

    // MARK: - After Allow

    /// Opens what the question said and still is so. By now it is the user's own action, so it goes
    /// on when the requesting terminal's connection or control went away; not when its Tab is gone,
    /// the server's setting became Never, or Batty is quitting.
    private func openShown(
        _ show: ChannelTerminalShow, _ plan: ProgramShowPlan, now: RemoteTerminalLookup.Answer, beside tabID: UUID, on server: RemoteServerRef
    ) -> RemoteRequestOutcome {
        guard !isQuitting(),
              RemoteHostRequestPolicyStore.programPolicy(pin: server.pin, defaults: preferences) != .never,
              let location = windows.lazy.compactMap({ $0.locate(tabID: tabID) }).first, let remote = location.tab.remote
        else { return .failed(nil) }
        if let shown = openedByHand(plan, at: location) { return ProgramShowPlan.outcome(shown) }
        guard case .found(let listing) = now else {
            remote.showRequestFailure(plan.entries.count == 1
                ? String(localized: "The terminal couldn't be opened: \(remote.server.name) didn't answer.")
                : String(localized: "The terminals couldn't be opened: \(remote.server.name) didn't answer."))
            return .failed(Self.noAnswerText)
        }
        var entries = plan.entries.map { entry in
            ProgramShowPlan.Entry(terminalID: entry.terminalID, item: ProgramShowPlan.onAllow(
                entry.item, now: listing.found(entry.terminalID), shown: shownAlready(entry.terminalID, at: location),
                access: { found in
                    let access = shownAccess(show.mode, found, on: server)
                    return access.types && remoteSignInNeeded(pin: server.pin) != nil ? .watch(.signIn) : access
                }))
        }
        let shortfall = plan.shortfall(entries, server: remote.server.name)
        var specs: [(index: Int, spec: RemoteTabSpec)] = []
        for (index, entry) in entries.enumerated() {
            guard case .open(let found, let access) = entry.item, case .open(_, let said) = plan.entries[index].item else { continue }
            var spec = remoteTabSpecFactory(remote.server, .attach(terminalID: entry.terminalID, role: access.role))
            // Also when somebody took control since the question: the user agreed to type.
            spec.isAgreedToControl = said.types
            spec.movesControlHere = access == .typeMovingControl
            spec.knownDescription = found.terminal.description
            spec.openedFor = Self.opener(of: found.terminal, asking: location.tab)
            specs.append((index, spec))
        }
        if !specs.isEmpty {
            guard let opened = showRemoteTerminals(specs.map(\.spec), beside: tabID, placement: show.placement, paneCount: plan.paneCount)
            else { return .failed(nil) }
            for ((index, _), location) in zip(specs, opened) {
                guard case .open(_, let access) = entries[index].item else { continue }
                logger.notice("program show: tab=\(tabID, privacy: .public) opened tab=\(location.tab.id, privacy: .public) role=\(access.role.rawValue, privacy: .public)")
                entries[index] = .init(terminalID: entries[index].terminalID, item: .shown(
                    .init(tabID: location.tab.id, paneID: location.pane.id, role: access.role, isNew: true)))
            }
        }
        if let shortfall { remote.showRequestFailure(shortfall, isList: plan.entries.count > 1) }
        return ProgramShowPlan.outcome(entries)
    }
}
