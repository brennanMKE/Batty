// AppStateStore+CloseSeveralTabs.swift

import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "CloseSeveralTabs")

/// Close Other Tabs, or the close of a Session, from the user's choice or
/// answer until each Tab is gone or stays.
@MainActor
final class CloseSeveralRun {
    let list: CloseList
    /// The Tabs whose terminals may end, each with its own check and end.
    var runs: [RemoteCloseRun] = []
    /// Tabs whose terminals were being ended already.
    var ending: [RemoteCloseRun] = []
    /// Tabs are closing, so nothing can take them over.
    var isCarryingOut = false
    var task: Task<Void, Never>?
    private(set) var isDropped = false

    init(list: CloseList) { self.list = list }

    func drop() {
        isDropped = true
        for run in runs where !run.isEnding { run.drop() }
    }
}

/// Every Tab follows the rule of ⌘W, with at most one question. Nothing ends
/// and nothing closes before the answer.
extension AppStateStore {
    /// Belfry allows 20 subscriptions at once, and Batty's views need some. A
    /// terminal that isn't looked at counts as one that may run a program.
    static let closeLooksPerServer = 12

    /// Only the user's own Close Other Tabs and Close reach this, through
    /// `WindowRuntime`. False when no terminal could end: then the Window
    /// closes the Tabs, and remote ones only disconnect.
    func closeSeveralForUser(_ list: CloseList, in window: WindowRuntime) -> Bool {
        if window.pendingCloseRequest?.kind == list.kind || window.closesSeveral.contains(where: { !$0.isDropped && $0.list.kind == list.kind }) { return true }
        let tabs = window.terminalTabs(for: list.kind).filter { list.tabIDs.contains($0.id) }
        let isOut = { (tab: TabRuntime) in self.remoteClosesInFlight[tab.id]?.isEnding == true }
        let alone = tabs.filter { !isOut($0) && closeEffect(of: $0) == .ends }
        let ending = tabs.filter(isOut)
        // This choice takes the place of another one that has done nothing yet.
        for other in window.closesSeveral where !other.isCarryingOut && !Set(other.list.tabIDs).isDisjoint(with: list.tabIDs) { other.drop() }
        guard !alone.isEmpty || !ending.isEmpty else { return false }
        let group = CloseSeveralRun(list: list)
        group.ending = ending.compactMap { remoteClosesInFlight[$0.id] }
        logger.notice("close of \(tabs.count, privacy: .public) tabs is checked: \(alone.count, privacy: .public) terminals may end")
        start(group, for: alone, in: window) { store in
            await store.decideCloseSeveral(group, in: window)
        }
        return true
    }

    private func start(_ group: CloseSeveralRun, for tabs: [TabRuntime], in window: WindowRuntime, _ work: @escaping @MainActor (AppStateStore) async -> Void) {
        for tab in tabs {
            guard let run = RemoteCloseRun(tab: tab) else { continue }
            remoteClosesInFlight[tab.id]?.drop()
            remoteClosesInFlight[tab.id] = run
            tab.remote?.isClosing = true
            group.runs.append(run)
        }
        window.closesSeveral.append(group)
        let task = Task { [weak self, weak window] in
            guard let self else { return }
            await work(self)
            for run in group.runs { letGo(run) }
            window?.closesSeveral.removeAll { $0 === group }
        }
        group.task = task
        for run in group.runs { run.task = task }
    }

    /// The Tab can be closed again, if it is still there.
    private func letGo(_ run: RemoteCloseRun) {
        guard remoteClosesInFlight[run.tabID] === run else { return }
        remoteClosesInFlight[run.tabID] = nil
        remoteTabs().first { $0.id == run.tabID }?.remote?.isClosing = false
    }

    /// False once Batty quits, the Window closed or another choice took over.
    private func goesOn(_ group: CloseSeveralRun) -> Bool { !group.isDropped && !isQuitting() }

    /// The same, and the servers may still be asked to end something.
    private func mayEnd(_ group: CloseSeveralRun) -> Bool {
        goesOn(group) && group.runs.allSatisfy { listedEndStillApplies(pin: $0.server.pin) }
    }

    private func openTabs(_ group: CloseSeveralRun, in window: WindowRuntime) -> [TabRuntime] {
        window.terminalTabs(for: group.list.kind).filter { group.list.tabIDs.contains($0.id) }
    }

    // MARK: - The check and the question

    private func decideCloseSeveral(_ group: CloseSeveralRun, in window: WindowRuntime) async {
        let checks = await check(group, looksAtProcess: true)
        guard mayEnd(group) else { return logger.notice("close of several tabs dropped") }
        // Read together, with nothing awaited until the Tabs close or the user is asked.
        let open = openTabs(group, in: window)
        let tabs = open.filter { tab in !group.ending.contains { $0.tabID == tab.id } }
        let rows = tabs.map { row(of: $0, group, checks) }
        let decision = CloseGroupDecision(rows: rows)
        guard decision.asks else {
            return await carryOut(group, zip(tabs, rows).map { ($0.id, CloseGroupDecision.effect(of: $1, after: .notAsked)) }, checks: checks, answer: .notAsked,
                                  looksAgain: false, in: window)
        }
        guard canAskAboutClose(in: window) else { return logger.notice("close of several tabs dropped: the window shows another sheet") }
        var ending: [UUID: PendingCloseRequest.Group.Ending] = [:]
        for (tab, row) in zip(tabs, rows) {
            guard ![.disconnects, .onlyCloses].contains(row), let run = group.runs.first(where: { $0.tabID == tab.id }) else { continue }
            ending[tab.id] = .init(terminalID: run.terminalID, bridge: ObjectIdentifier(run.bridge), row: row)
        }
        window.pendingCloseRequest = window.question(for: CloseList(kind: group.list.kind, tabIDs: open.map(\.id)), decision, ending: ending)
    }

    private func row(of tab: TabRuntime, _ group: CloseSeveralRun, _ checks: [UUID: RemoteCloseCheck]) -> CloseGroupDecision.Row {
        guard let run = group.runs.first(where: { $0.tabID == tab.id }), let check = checks[tab.id], self.tab(of: run) != nil else {
            return WindowRuntime.rowWithoutEnding(tab)
        }
        let needsSignIn = remoteSignInNeeded(pin: run.server.pin) != nil
        return switch stillHolds(check, for: run) {
        case .alone(let activity): .alone(activity, server: run.server, needsSignIn: needsSignIn)
        case .failed(let refused): .alone(.unknown, server: run.server, needsSignIn: refused || needsSignIn)
        case .notAlone: .disconnects
        case .gone: .gone
        }
    }

    /// Checks all Tabs at the same time, with one time limit, and asks each
    /// server once.
    private func check(_ group: CloseSeveralRun, looksAtProcess: Bool) async -> [UUID: RemoteCloseCheck] {
        guard !group.runs.isEmpty else { return [:] }
        let clock = remoteCloseClock
        let limit = Task { await clock.sleep(for: Self.remoteCloseCheckLimit) }
        defer { limit.cancel() }
        var listings: [String: Task<RemoteCloseListing, Never>] = [:]
        var looks: [String: Int] = [:]
        var checks: [(UUID, Task<RemoteCloseCheck, Never>)] = []
        for run in group.runs {
            let (server, pin) = (run.server, run.server.pin)
            let listing = listings[pin] ?? Task { await self.lookUpForClose(server: server) }
            listings[pin] = listing
            looks[pin, default: 0] += 1
            let mayLook = looksAtProcess && looks[pin, default: 0] <= Self.closeLooksPerServer
            checks.append((run.tabID, Task {
                await self.checkRemoteClose(run, looksAtProcess: mayLook, shared: RemoteCloseShared(listing: listing, limit: limit))
            }))
        }
        var results: [UUID: RemoteCloseCheck] = [:]
        for (tabID, check) in checks { results[tabID] = await check.value }
        return results
    }

    // MARK: - The answer

    /// **End All**, **Sign In and End All…** or **Keep Running**.
    func answerCloseSeveral(_ request: PendingCloseRequest, _ answer: CloseGroupDecision.Answer, in window: WindowRuntime) {
        guard let asked = request.group else { return }
        let group = CloseSeveralRun(list: CloseList(kind: request.kind, tabIDs: asked.tabIDs))
        let tabs = openTabs(group, in: window)
        var effects: [(UUID, CloseGroupDecision.Effect)] = []
        var ending: [TabRuntime] = []
        for tab in tabs {
            if let run = remoteClosesInFlight[tab.id], run.isEnding {
                group.ending.append(run)
                continue
            }
            guard let about = asked.ending[tab.id] else {
                effects.append((tab.id, tab.isRemote ? .disconnects : .closes))
                continue
            }
            // Another terminal than the one that the question was about.
            guard let bridge = tab.remoteBridge, ObjectIdentifier(bridge) == about.bridge, tab.remote?.terminalID == about.terminalID else {
                logger.notice("close: tab \(tab.id, privacy: .public) changed while the question showed and stays")
                continue
            }
            let effect = CloseGroupDecision.effect(of: about.row, after: answer)
            effects.append((tab.id, effect))
            if effect.ends { ending.append(tab) }
        }
        // Idle terminals are looked at again: the question can have been open for
        // long. After End All only if the question named no program.
        let looksAgain = answer == .keepRunning || !asked.namesActivity
        start(group, for: ending, in: window) { store in
            if answer == .endAll {
                guard await store.signIn(to: asked.signIns), store.mayEnd(group) else { return logger.notice("close of several tabs dropped") }
            }
            await store.carryOut(group, effects, checks: nil, answer: answer, looksAgain: looksAgain, in: window)
        }
    }

    /// Once for each account. False when the user cancels one.
    private func signIn(to servers: [RemoteServerRef]) async -> Bool {
        var signedIn: Set<GatewayAccountKey> = []
        let key = { (server: RemoteServerRef) in self.remoteServerDirectory.account(pin: server.pin).map(GatewayAccountKey.init) }
        for server in servers {
            if let known = key(server), signedIn.contains(known) { continue }
            guard await signInToRemoteServer(server, recent: true) else { return false }
            if let known = key(server) { signedIn.insert(known) }
        }
        return true
    }

    // MARK: - Carrying it out

    /// `checks` nil: the servers are asked again first. The Session goes last,
    /// and stays when one of its Tabs does.
    private func carryOut(_ group: CloseSeveralRun, _ effects: [(UUID, CloseGroupDecision.Effect)], checks: [UUID: RemoteCloseCheck]?,
                          answer: CloseGroupDecision.Answer, looksAgain: Bool, in window: WindowRuntime) async {
        guard goesOn(group) else { return }
        group.isCarryingOut = true
        // Closed one by one they would give up their places in the running Project.
        let members = group.list.kind.sessionID == nil ? [] : Set(openTabs(group, in: window).filter { $0.runSlot != nil || $0.remoteBridge?.isRunMember == true }.map(\.id))
        for (tabID, effect) in effects where !members.contains(tabID) {
            switch effect {
            case .ends, .endsIfStillIdle: break
            case .disconnects: window.disconnectTab(id: tabID)
            case .closesUnrecorded: closeTabUnrecorded(id: tabID)
            case .closes:
                // A program that started since the question didn't name one.
                if looksAgain, let tab = window.locate(tabID: tabID)?.tab, WindowRuntime.activityToConfirm(of: tab) != .idle { continue }
                window.closeTab(id: tabID)
            }
        }
        let found = if let checks { checks } else { await check(group, looksAtProcess: looksAgain) }
        let ending = Set(effects.filter(\.1.ends).map(\.0))
        let ends = group.runs.filter { ending.contains($0.tabID) }.map { run in
            Task {
                await self.end(run, of: group, check: found[run.tabID] ?? .failed(needsSignIn: false), answer: answer, looksAgain: looksAgain, in: window)
            }
        }
        for end in ends { await end.value }
        for run in group.ending { await run.task?.value }
        guard goesOn(group), let sessionID = group.list.kind.sessionID, window.sessions.contains(where: { $0.id == sessionID }) else { return }
        let left = window.terminalTabs(for: group.list.kind).map(\.id)
        if left.allSatisfy(members.contains) {
            window.removeSession(id: sessionID)
        } else {
            for tabID in left where members.contains(tabID) { window.closeTab(id: tabID) }
        }
    }

    /// Ends one terminal and closes its Tab. Else the Tab disconnects, or stays
    /// and says why. Nothing is awaited between the last look at the Tab and
    /// the send.
    private func end(_ run: RemoteCloseRun, of group: CloseSeveralRun, check: RemoteCloseCheck, answer: CloseGroupDecision.Answer, looksAgain: Bool,
                     in window: WindowRuntime) async {
        defer { letGo(run) }
        // One that moved to another Pane or Session isn't meant any more.
        guard goesOn(group), let tab = tab(of: run), openTabs(group, in: window).contains(where: { $0 === tab }) else { return }
        let keeps = answer == .keepRunning
        func notEnded(_ why: String) {
            if keeps { closeTab(id: run.tabID) } else { tab.remote?.showWhyItStayed(why) }
        }
        let name = run.server.name
        switch stillHolds(check, for: run) {
        case .gone:
            closeTabUnrecorded(id: run.tabID)
            return remoteTerminalRegistry.noteChanged(pin: run.server.pin)
        case .notAlone:
            return closeTab(id: run.tabID)
        case .failed:
            return notEnded(RemoteTabStatusText.notEndedCouldNotCheck(server: name))
        case .alone(let activity):
            // Without a question the terminal was idle a moment ago.
            if answer == .notAsked || looksAgain, activity != .idle {
                return notEnded(activity == .unknown ? RemoteTabStatusText.notEndedCouldNotTell(server: name) : RemoteTabStatusText.notEndedProgramRuns(server: name))
            }
            if keeps, remoteSignInNeeded(pin: run.server.pin) != nil { return closeTab(id: run.tabID) }
        }
        switch await endRemoteTerminal(for: run) {
        case .ended: break
        case .notSent: if keeps, goesOn(group) { closeTab(id: run.tabID) }
        case .noAnswer: tab.remote?.showWhyItStayed(RemoteTabStatusText.endNotAnswered(server: name))
        case .failed(let error):
            if keeps, error.category == .needsSignIn { closeTab(id: run.tabID) } else { tab.remote?.showWhyItStayed(error.message) }
        }
    }
}
