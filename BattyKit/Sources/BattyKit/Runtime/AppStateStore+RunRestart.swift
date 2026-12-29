// AppStateStore+RunRestart.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RunRestart")

/// The question before a Tab's startup command runs again on its server.
struct RestartTabRequest: Identifiable, Equatable {
    /// The question's own, a new one each time it is asked.
    let id: UUID
    let restartID: UUID
    let tabName: String
    let serverName: String
    /// Empty when the command can't be shown.
    let rows: [ProjectStartupCommandRow]
    /// Set when it can only be restarted without its command.
    var obstacle: RunCommandApproval.Obstacle?
    /// The last Restart of this Tab had no clear answer.
    var mayHaveRun = false
    /// The Tab never had a terminal.
    var isFirst = false
}

/// A Restart from its request to its end.
struct PendingRunRestart {
    typealias Completion = (ProjectRunProblem?) -> Void

    var tabID: UUID
    var key: ProjectRunKey
    var place: RunPlace
    var server: RemoteServerRef
    var tabName: String
    var projectName: String
    /// The place as the question showed it.
    var asked: RunSlot?
    /// Runs once, with what the user has to know.
    var completion: Completion?
    var openingSheet: Task<Void, Never>?
    var isSent = false
    /// The user stopped waiting after it was sent. No further copy goes out, and it says nothing
    /// more, but the Tab still shows what the first one started.
    var isUnwatched = false
}

/// Restart (#1135): starts the ended terminal of one Tab of a running Project again, at the same
/// place. **Start** is the same for a place that never got a terminal. All of it is behind
/// `FeatureFlags.projectRuns`, and only a click leads here.
///
/// `ProjectRunOpener.restart` is the only sender. The question names the command, unless it is one
/// that the user approved for this Project, and the place is read again after it.
extension AppStateStore {
    /// Whether Restart is offered for `tab`: its Project runs, and its own terminal is over
    /// (`RemoteTabControl.offers` looks at that).
    func canRestart(_ tab: TabRuntime) -> Bool {
        guard featureFlags.projectRuns, remoteTerminalsEnabled, tab.runSlot != nil, let remote = tab.remote, remote.terminalID != nil || tab.remoteBridge?.startsPlace != nil,
              remote.projectEnd == nil, let session = window(holdingTab: tab.id)?.locate(tabID: tab.id)?.session, let run = session.run,
              run.pin == remote.server.pin, !session.isEndingRun, !isRunOver(session) else { return false }
        return heldRemoteLayout?.holds(sessionID: session.id) != true && remoteServerDirectory.servers.contains { $0.pin == run.pin }
    }

    /// Asks the server what is in the Tab's place, then the user if a command would run. A second
    /// request for the same Tab brings the question forward. Call from an event handler.
    func requestRestart(tabID: UUID, completion: PendingRunRestart.Completion? = nil) {
        if let (id, pending) = pendingRunRestarts.first(where: { $0.value.tabID == tabID }) {
            if pending.isUnwatched {
                pendingRunRestarts[id]?.isUnwatched = false
                pendingRunRestarts[id]?.completion = completion
                showRestartingSheetSoon(id)
            }
            if let window = windows.first(where: { $0.pendingRestarts.contains { $0.restartID == id } }) { activateWindow(window) }
            return
        }
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), remoteTabOffers(for: tab).restart, let slot = tab.runSlot,
              let terminal = tab.remote?.terminalID ?? (tab.remoteBridge?.startsPlace == nil ? nil : ""), let session = window(holdingTab: tabID)?.locate(tabID: tabID)?.session, let run = session.run,
              let server = remoteServerDirectory.servers.first(where: { $0.pin == run.pin }) else {
            completion?(nil)
            return
        }
        let id = UUID()
        pendingRunRestarts[id] = PendingRunRestart(
            tabID: tabID, key: ProjectRunKey(projectID: run.projectID, pin: run.pin), place: RunPlace(runID: run.runID, slot: slot, terminal: terminal),
            server: server, tabName: TabTitleFormatter.chipTitle(for: tab, usesSuggestedName: false), projectName: runningProjectName(of: session), completion: completion)
        logger.notice("restart tab \(tabID, privacy: .public) on \(server.logLabel, privacy: .public) requested")
        runRestartTask = Task { await goOn(id, answer: nil) }
    }

    /// The question's buttons. A question that is no longer up is ignored.
    func confirmRestart(questionID: UUID, runsCommand: Bool) {
        guard let request = takeQuestion(questionID) else { return }
        logger.notice("restart confirmed, command \(runsCommand, privacy: .public)")
        // What can't run was never offered.
        let runs = runsCommand && request.obstacle == nil
        runRestartTask = Task { await goOn(request.restartID, answer: runs) }
    }

    /// Cancel, Escape, or the Window of the question closed.
    func cancelRestart(questionID: UUID) {
        guard let request = takeQuestion(questionID) else { return }
        finish(request.restartID, with: nil)
    }

    /// The Cancel of the sheet that waits for the server. Nothing is sent after it. A Restart that
    /// was sent can't be taken back, so the user hears that it may have worked.
    func cancelRestart(id: UUID) {
        guard let pending = pendingRunRestarts[id] else { return }
        guard pending.isSent else {
            finish(id, with: nil)
            return
        }
        withdrawRestartingSheet(id)
        pendingRunRestarts[id]?.isUnwatched = true
        pendingRunRestarts[id]?.completion = nil
        pending.completion?(.ofRestart(.unclear(nil), tab: pending.tabName, server: pending.server.name, isFirst: pending.place.isUnstarted))
    }

    /// Remote Terminals was turned off, or a server unpaired.
    func dropStaleRestarts() {
        for request in windows.flatMap(\.pendingRestarts) {
            guard let pending = pendingRunRestarts[request.restartID], !stillApplies(pending) else { continue }
            cancelRestart(questionID: request.id)
        }
    }

    /// The places on `pin` that get a new terminal now. A check of the Session must not give it a second Tab.
    func placesBeingRestarted(pin: String) -> Set<String> {
        Set(pendingRunRestarts.values.lazy.filter { $0.key.pin == pin && $0.isSent }.map(\.place.slot))
    }

    private func takeQuestion(_ questionID: UUID) -> RestartTabRequest? {
        guard let window = windows.first(where: { $0.pendingRestarts.contains { $0.id == questionID } }),
              let request = window.pendingRestarts.first(where: { $0.id == questionID }) else { return nil }
        window.pendingRestarts.removeAll { $0.id == questionID }
        return pendingRunRestarts[request.restartID] == nil ? nil : request
    }

    // MARK: - The steps

    /// Up to the question, or to the end. `answer` is the user's, whether to run the command.
    private func goOn(_ id: UUID, answer: Bool?) async {
        guard await enter(id), let pending = pendingRunRestarts[id] else { return }
        let opener = runOpener(pending.key.projectID, on: pending.server)
        let look = await opener.look(at: pending.place)
        guard let pending = applying(id) else { return }
        switch look {
        case .ended(let slot, let run):
            let approval = RunCommandApproval([slot], names: [slot.slot: pending.tabName])
            let runs: Bool
            if approval.isEmpty {
                runs = false
            } else if let answer, let asked = pending.asked, (asked.command, asked.folder) == (slot.command, slot.folder) {
                runs = answer
            } else {
                let pastes = approval.needsPaste ? await opener.pastesNow() : true
                guard let pending = applying(id) else { return }
                let obstacle = approval.obstacle(pastes: pastes), mayHaveRun = unclearRestarts[pending.tabID] == pending.place
                guard obstacle == nil, !mayHaveRun, answer == nil, approval.isApproved(
                    in: savedProject(pending.key, on: pending.server), pin: pending.key.pin, runFolder: run.snapshot.folder,
                    home: remoteServerHomes.home(pin: pending.key.pin)) else {
                    ask(id, slot, approval, obstacle: obstacle, mayHaveRun: mayHaveRun)
                    return
                }
                runs = true
            }
            await send(id, slot, runsCommand: runs, with: opener)
        case .moved(let slot, _):
            show(slot, id)
        case .stillRuns, .hidden, .gone, .over, .failed:
            finish(id, after: .changed(look))
        }
    }

    private func send(_ id: UUID, _ slot: RunSlot, runsCommand: Bool, with opener: ProjectRunOpener) async {
        guard let pending = pendingRunRestarts[id] else { return }
        let outcome = await opener.restart(pending.place, slot, runsCommand: runsCommand, grid: grid(for: pending.tabID)) {
            guard let pending = pendingRunRestarts[id], stillApplies(pending), !pending.isUnwatched else { return false }
            if !pending.isSent {
                pendingRunRestarts[id]?.isSent = true
                showRestartingSheetSoon(id)
            }
            return true
        }
        logger.notice("restart of tab \(pending.tabID, privacy: .public): \(outcome.logName, privacy: .public)")
        remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
        guard pendingRunRestarts[id] != nil else { return }
        switch outcome {
        case .shows(let slot, _):
            show(slot, id)
        case .cannotRun:
            // It could a moment ago, so the user hears why it can't now.
            let approval = RunCommandApproval([slot], names: [slot.slot: pending.tabName])
            ask(id, slot, approval, obstacle: approval.obstacle(pastes: false), mayHaveRun: false)
        default:
            finish(id, after: outcome)
        }
    }

    /// The sign-in, if the server needs one, and the turn. False when it is over.
    private func enter(_ id: UUID) async -> Bool {
        guard let pending = pendingRunRestarts[id] else { return false }
        if remoteSignInNeeded(pin: pending.key.pin) != nil {
            guard await signInIfAsked(on: pending.server, stillWanted: { pendingRunRestarts[id] != nil }) else {
                finish(id, with: nil)
                return false
            }
        }
        guard pendingRunRestarts[id] != nil else { return false }
        showRestartingSheetSoon(id)
        while await waitedForRunTurn(pending.key, id) {
            guard pendingRunRestarts[id] != nil else { return false }
        }
        await waitForRunPlaces()
        return applying(id) != nil
    }

    /// Nil, and it is over, when the user cancelled, closed the Tab or turned Remote Terminals off.
    private func applying(_ id: UUID) -> PendingRunRestart? {
        guard let pending = pendingRunRestarts[id] else { return nil }
        guard stillApplies(pending) else {
            finish(id, with: nil)
            return nil
        }
        return pending
    }

    private func stillApplies(_ pending: PendingRunRestart) -> Bool {
        featureFlags.projectRuns && listedEndStillApplies(pin: pending.key.pin) && remoteTabs().contains { $0.id == pending.tabID }
    }

    /// The new terminal starts with the size that the Tab has here.
    func grid(for tabID: UUID) -> TerminalGrid? {
        guard let pane = window(holdingTab: tabID)?.locate(tabID: tabID)?.pane else { return nil }
        return pane.tabs.first { $0.id == tabID }?.remoteBridge?.lastViewport
            ?? pane.activeTab?.terminal.surfaceSize.map { TerminalGrid(columns: $0.columns, rows: $0.rows) }
    }

    // MARK: - Its sheets

    private func ask(_ id: UUID, _ slot: RunSlot, _ approval: RunCommandApproval, obstacle: RunCommandApproval.Obstacle?, mayHaveRun: Bool) {
        withdrawRestartingSheet(id)
        // The user can take their time, and an Open doesn't wait for that.
        projectRunTurns.leave(id)
        guard let pending = pendingRunRestarts[id], !pending.isUnwatched, let window = window(holdingTab: pending.tabID) else {
            finish(id, with: nil)
            return
        }
        pendingRunRestarts[id]?.asked = slot
        window.pendingRestarts.append(RestartTabRequest(
            id: UUID(), restartID: id, tabName: pending.tabName, serverName: pending.server.name,
            rows: approval.rows(server: pending.server.name), obstacle: obstacle, mayHaveRun: mayHaveRun, isFirst: pending.place.isUnstarted))
        if auxiliaryWindowIsKey { activateWindow(window) }
    }

    /// While the server takes its time, before the question and after it.
    private func showRestartingSheetSoon(_ id: UUID) {
        guard let pending = pendingRunRestarts[id], !pending.isUnwatched else { return }
        withdrawRestartingSheet(id)
        pendingRunRestarts[id]?.openingSheet = openingSheet(id) { [weak self] in
            guard let now = self?.pendingRunRestarts[id], !now.isUnwatched else { return nil }
            if now.isSent, pending.place.isUnstarted {
                return String(localized: "Starting \u{201C}\(pending.tabName)\u{201D} on \(pending.server.name)\u{2026}", comment: "The terminal of a Tab is being started on a server; the arguments are the Tab's and the server's name")
            }
            return now.isSent
                ? String(localized: "Restarting \u{201C}\(pending.tabName)\u{201D} on \(pending.server.name)\u{2026}", comment: "The terminal of a Tab is being started again on a server; the arguments are the Tab's and the server's name")
                : String(localized: "Asking \(pending.server.name) about \u{201C}\(pending.tabName)\u{201D}\u{2026}", comment: "Before a Tab's terminal is started again on its server; the arguments are the server's and the Tab's name")
        }
    }

    private func withdrawRestartingSheet(_ id: UUID) {
        pendingRunRestarts[id]?.openingSheet?.cancel()
        pendingRunRestarts[id]?.openingSheet = nil
        removeOpeningSheet(of: id)
    }

    // MARK: - Its end

    /// The Tab shows what is in its place now. Its old output is gone with it.
    private func show(_ slot: RunSlot, _ id: UUID) {
        guard let pending = pendingRunRestarts[id] else { return }
        if let tab = remoteTabs().first(where: { $0.id == pending.tabID }), (tab.remote?.terminalID ?? "") == pending.place.terminal {
            replaceRunTab(tab, on: pending.server, with: slot)
        }
        finish(id, with: nil)
    }

    private func finish(_ id: UUID, after outcome: RunRestartOutcome) {
        guard let pending = pendingRunRestarts[id] else { return }
        switch outcome {
        case .changed(.failed(let error)), .refused(let error): noteSignIn(neededBy: .failed(error), on: pending.server)
        case .changed(.over), .changed(.gone):
            // Its Tabs then say so (`checkRuns`).
            window(holdingTab: pending.tabID)?.locate(tabID: pending.tabID)?.session.isRunCheckDue = true
            remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
        case .unclear, .mayHaveStarted: unclearRestarts[pending.tabID] = pending.place
        default: break
        }
        let isSaved = projectStore.project(id: pending.key.projectID) != nil
        finish(id, with: .ofRestart(outcome, tab: pending.tabName, project: pending.projectName, server: pending.server.name, isSaved: isSaved, isFirst: pending.place.isUnstarted))
    }

    private func finish(_ id: UUID, with problem: ProjectRunProblem?) {
        withdrawRestartingSheet(id)
        projectRunTurns.leave(id)
        let completion = pendingRunRestarts.removeValue(forKey: id)?.completion
        completion?(problem)
    }

    /// A Tab on `slot`'s terminal in place of the ended `tab`, with its place in the Pane, its name,
    /// background and what is saved for it. It takes no focus from another Tab or Pane. `watches`:
    /// nobody here asked for that terminal, so control stays the user's to take.
    func replaceRunTab(_ tab: TabRuntime, on server: RemoteServerRef, with slot: RunSlot, watches: Bool = false) {
        guard let terminalID = slot.terminal, let window = window(holdingTab: tab.id), let place = window.locate(tabID: tab.id),
              let index = place.pane.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        takeArrangement(of: place.session)
        defer { noteArrangementShown(place.session) }
        let isActive = place.pane.activeTabID == tab.id
        unclearRestarts[tab.id] = nil
        func closeOld() {
            remoteTabsBeingReplaced.insert(tab.id)
            closeTabUnrecorded(id: tab.id)
            remoteTabsBeingReplaced.remove(tab.id)
        }
        // A check of the Session can have given it a Tab already.
        if let shown = place.session.tree.allPanes.lazy.flatMap(\.tabs).first(where: { $0.remote?.terminalID == terminalID && $0.remote?.server.pin == server.pin }) {
            if isActive { place.session.tree.allPanes.first { $0.tabs.contains { $0.id == shown.id } }?.activeTabID = shown.id }
            closeOld()
            return
        }
        var spec = remoteTabSpecFactory(server, .runMember(terminalID: terminalID))
        spec.knownDescription = tab.remote?.metadata?.description
        spec.watchesRunMember = watches
        spec = stampingRemoteControl(spec)
        // Add first, close second, so the Pane never empties and collapses.
        guard let new = place.pane.addRemoteTab(spec, select: isActive, at: index) else { return }
        new.runSlot = slot.slot
        new.titleOverride = tab.titleOverride
        new.arrivedImages = tab.arrivedImages
        new.restoreBackgroundOverride(tab.backgroundOverride, pendingImage: tab.pendingTabImage)
        new.projectBackgroundSeed = tab.projectBackgroundSeed
        (new.projectStartupCommand, new.startupCommandRecord, new.isAddedToRun) = (tab.projectStartupCommand, tab.startupCommandRecord, tab.isAddedToRun)
        if [.exited, .lost].contains(slot.state) { new.remoteBridge?.noteFoundOver() }
        place.session.runClosed?.remove(terminalID)
        wireCreateRefusal(new)
        wireRegistry(new, spec: spec)
        wireDemotion(new)
        wireProgramRequests(new)
        closeOld()
        logger.notice("tab \(new.id, privacy: .public) took the place of ended tab \(tab.id, privacy: .public)")
    }
}
