// AppStateStore+ProjectStartAgain.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectStartAgain")

/// The question before a lost Project's startup commands run again on its server.
struct StartAgainRequest: Identifiable, Equatable {
    /// The question's own, a new one each time it is asked.
    let id: UUID
    let startID: UUID
    let projectName: String
    let serverName: String
    let tabCount: Int
    /// How many of them have no Tab in the Session now.
    var unshownCount = 0
    let commandCount: Int
    /// Without a command that can't be shown.
    let rows: [ProjectStartupCommandRow]
    /// Set when it can only be started without its commands.
    var obstacle: RunCommandApproval.Obstacle?
    /// The last start of this Session had no clear answer.
    var mayHaveRun = false
}

/// How a Start Project Again ended.
enum StartAgainEnd: Equatable {
    /// The Session shows what runs, with what the user should know about it.
    case shown(note: ProjectRunProblem?)
    case cancelled
    case failed(ProjectRunProblem)
    /// The server has nothing to bring back, so the saved Project opens as usual, on this server if
    /// it is saved for another one. Nothing was started yet.
    case opensAsSaved(ProjectRunKey, onServer: ProjectRemote?)
    /// The same for a Project that isn't saved here and has terminals without a run.
    case attaches(ProjectRunKey)
}

/// A Start Project Again from its request to its end.
struct PendingStartAgain {
    typealias Completion = (StartAgainEnd) -> Void

    var key: ProjectRunKey
    var sessionID: UUID
    var server: RemoteServerRef
    var name: String
    /// The commands and folders as the question showed them.
    var asked: RunCommandApproval?
    /// Runs once.
    var completion: Completion?
    var openingSheet: Task<Void, Never>?
    var opener: ProjectRunOpener?
    /// The look or the start that it waits for now.
    var work: Task<ProjectRunOutcome, Never>?

    var isSent: Bool { opener?.firstSentAt != nil }
}

/// Start Project Again (#1135): after a restart of the server, all Tabs of a Project come back in
/// the Session that showed it. All of it is behind `FeatureFlags.projectRuns`, and only a click
/// leads here: neither a check of the Session nor the server's answer starts anything.
///
/// `ProjectRunOpener.startAgain` is the only sender. The commands are the server's own, those that
/// the Project was started with. The question names them, unless they are the ones that the user
/// approved for this Project, and the server is asked again after it.
extension AppStateStore {
    /// Whether Start Project Again is offered for `session`: what it showed is over, and there is
    /// something to start, or the last start got no clear answer.
    func canStartAgain(_ session: SessionRuntime) -> Bool {
        guard featureFlags.projectRuns, remoteTerminalsEnabled, let run = session.run, !session.isEndingRun,
              heldRemoteLayout?.holds(sessionID: session.id) != true, remoteServerDirectory.servers.contains(where: { $0.pin == run.pin }),
              // The same permission.
              mayEndProjects(on: run.pin) else { return false }
        if unclearStartsAgain[session.id] == run.runID { return true }
        guard isRunOver(session) else { return false }
        return switch session.runEnd?.reason {
        case .startedAgain: false
        case .lost: true
        case .ended, nil: projectStore.project(id: run.projectID) != nil
        }
    }

    /// The same for a Tab's menu: one of the Project's.
    func canStartAgain(from tab: TabRuntime) -> SessionRuntime? {
        guard tab.isRemote, let session = window(holdingTab: tab.id)?.locate(tabID: tab.id)?.session, canStartAgain(session),
              runTabs(of: session).contains(where: { $0 === tab }) else { return nil }
        return session
    }

    /// Asks the server what became of the Project, then the user if commands would run. A second
    /// request for the same Project brings the question forward. Call from an event handler.
    func requestStartAgain(sessionID: UUID, completion: PendingStartAgain.Completion? = nil) {
        guard let session = session(id: sessionID), canStartAgain(session), let run = session.run,
              let server = remoteServerDirectory.servers.first(where: { $0.pin == run.pin }) else {
            completion?(.cancelled)
            return
        }
        let key = ProjectRunKey(projectID: run.projectID, pin: run.pin)
        if let id = pendingStartsAgain.first(where: { $0.value.key == key })?.key {
            if let window = windows.first(where: { $0.pendingStartsAgain.contains { $0.startID == id } }) { activateWindow(window) }
            completion?(.cancelled)
            return
        }
        let id = UUID()
        pendingStartsAgain[id] = PendingStartAgain(key: key, sessionID: sessionID, server: server, name: runningProjectName(of: session), completion: completion)
        logger.notice("start project \(key.projectID, privacy: .public) again on \(server.logLabel, privacy: .public) requested")
        startAgainTask = Task { await goOn(id, answer: nil) }
    }

    /// The question's buttons. A question that is no longer up is ignored.
    func confirmStartAgain(questionID: UUID, runsCommands: Bool) {
        guard let request = takeQuestion(questionID) else { return }
        logger.notice("start again confirmed, commands \(runsCommands, privacy: .public)")
        // What can't run was never offered.
        let runs = runsCommands && request.obstacle == nil
        startAgainTask = Task { await goOn(request.startID, answer: runs) }
    }

    /// Cancel, Escape, or the Window of the question closed.
    func cancelStartAgain(questionID: UUID) {
        guard let request = takeQuestion(questionID) else { return }
        finish(request.startID, with: .cancelled)
    }

    /// The Cancel of the sheet that waits for the server. Nothing is sent after it. A start that was
    /// sent can't be taken back, so the user hears that it may have worked.
    func cancelStartAgain(id: UUID) {
        guard let pending = pendingStartsAgain[id] else { return }
        guard pending.isSent else {
            finish(id, with: .cancelled)
            return
        }
        noteUnclear(pending)
        finish(id, with: .failed(.mayHaveStartedAgain(server: pending.server.name)))
    }

    /// Remote Terminals was turned off, a server unpaired, or the Session closed.
    func dropStaleStartsAgain() {
        for (id, pending) in pendingStartsAgain where !stillApplies(pending) {
            if let request = windows.lazy.flatMap(\.pendingStartsAgain).first(where: { $0.startID == id }) {
                cancelStartAgain(questionID: request.id)
            } else {
                cancelStartAgain(id: id)
            }
        }
    }

    /// Its start is on the way, so what the server says of its old run is out of date.
    func isBeingStartedAgain(_ session: SessionRuntime) -> Bool {
        pendingStartsAgain.values.contains { $0.sessionID == session.id && $0.isSent }
    }

    private func takeQuestion(_ questionID: UUID) -> StartAgainRequest? {
        guard let window = windows.first(where: { $0.pendingStartsAgain.contains { $0.id == questionID } }),
              let request = window.pendingStartsAgain.first(where: { $0.id == questionID }) else { return nil }
        window.pendingStartsAgain.removeAll { $0.id == questionID }
        return pendingStartsAgain[request.startID] == nil ? nil : request
    }

    // MARK: - The steps

    /// Up to the question, or to the end. `answer` is the user's, whether to run the commands.
    private func goOn(_ id: UUID, answer: Bool?) async {
        guard await enter(id) else { return }
        for _ in 0..<Self.mostServerLooks {
            guard let pending = applying(id) else { return }
            let opener = runOpener(pending.key.projectID, on: pending.server)
            opener.isWanted = { [weak self] in self?.isWanted(id) == true }
            pendingStartsAgain[id]?.opener = opener
            var outcome = await work(id) { await opener.look(beforeStart: true) }
            guard let pending = applying(id), let session = session(id: pending.sessionID) else { return }
            if isStillEnding(outcome, pending.key) { outcome = .ending }
            guard case .notRunning(isLost: true) = outcome, let run = opener.lostRun, isOfThis(run, session) || projectStore.project(id: pending.key.projectID) == nil else {
                finish(id, after: outcome)
                return
            }
            let approval = RunCommandApproval(run.slots, names: names(of: run, in: session))
            let obstacle = approval.obstacle(pastes: opener.pastesCommands)
            let mayHaveRun = unclearStartsAgain[session.id] != nil && unclearStartsAgain[session.id] == session.run?.runID
            let runsCommands: Bool
            if approval.isEmpty {
                runsCommands = false
            } else if let answer, pending.asked?.runsTheSame(as: approval) == true, !answer || obstacle == nil {
                runsCommands = answer
            } else if answer == nil, obstacle == nil, !mayHaveRun, approval.isApproved(
                in: projectStore.project(id: pending.key.projectID), pin: pending.key.pin, runFolder: run.snapshot.folder) {
                runsCommands = true
            } else {
                ask(id, about: run, approval, obstacle: obstacle, mayHaveRun: mayHaveRun)
                return
            }
            showStartingSheetSoon(id, isStarting: true)
            let (name, grid) = (pending.name, grid(for: session))
            outcome = await work(id) { await opener.startAgain(named: name, runsCommands: runsCommands, grid: grid) }
            remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
            // After a cancel the user has heard that it may have started.
            guard pendingStartsAgain[id] != nil else { return }
            if outcome == .startOver { continue }
            finish(id, after: outcome)
            return
        }
        finish(id, after: .startOver)
    }

    /// Runs `body` so that a cancel can end it.
    private func work(_ id: UUID, _ body: @escaping @MainActor () async -> ProjectRunOutcome) async -> ProjectRunOutcome {
        let task = Task { await body() }
        pendingStartsAgain[id]?.work = task
        let outcome = await task.value
        pendingStartsAgain[id]?.work = nil
        return outcome
    }

    /// The sign-in, if the server needs one, and the turn. False when it is over.
    private func enter(_ id: UUID) async -> Bool {
        guard let pending = pendingStartsAgain[id] else { return false }
        if remoteSignInNeeded(pin: pending.key.pin) != nil {
            guard await signInIfAsked(on: pending.server, stillWanted: { pendingStartsAgain[id] != nil }) else {
                finish(id, with: .cancelled)
                return false
            }
        }
        guard pendingStartsAgain[id] != nil else { return false }
        showStartingSheetSoon(id, isStarting: false)
        while await waitedForRunTurn(pending.key, id) {
            guard pendingStartsAgain[id] != nil else { return false }
        }
        await waitForRunPlaces()
        return applying(id) != nil
    }

    /// Nil, and it is over, when the user cancelled, closed the Session or turned Remote Terminals off.
    private func applying(_ id: UUID) -> PendingStartAgain? {
        guard let pending = pendingStartsAgain[id] else { return nil }
        guard stillApplies(pending) else {
            cancelStartAgain(id: id)
            return nil
        }
        return pending
    }

    private func isWanted(_ id: UUID) -> Bool { pendingStartsAgain[id].map(stillApplies) == true }

    private func stillApplies(_ pending: PendingStartAgain) -> Bool {
        featureFlags.projectRuns && listedEndStillApplies(pin: pending.key.pin)
            && session(id: pending.sessionID).map { $0.run?.projectID == pending.key.projectID && $0.run?.pin == pending.key.pin } == true
    }

    /// Whether the places of `run` are this Session's. Another Mac can have started the Project anew,
    /// with other places.
    private func isOfThis(_ run: RunStatus, _ session: SessionRuntime) -> Bool {
        let places = Set(run.slots.map(\.slot))
        return run.id == session.run?.runID || runTabs(of: session).contains { place(of: $0, in: session).map(places.contains) == true }
            // Those of closed Tabs.
            || !places.isDisjoint(with: session.runSlots.values)
    }

    private func place(of tab: TabRuntime, in session: SessionRuntime) -> String? {
        tab.runSlot ?? tab.remote?.terminalID.flatMap { session.runSlots[$0] }
    }

    /// Each place as the user knows it: by its Tab here, or by the name that the server keeps.
    private func names(of run: RunStatus, in session: SessionRuntime) -> [String: String] {
        var names: [String: String] = [:]
        let titles = run.arrangement.flatMap(RunArrangement.init(decoding:))?.titles ?? [:]
        for (index, slot) in run.slots.enumerated() {
            names[slot.slot] = RunText.title(slot.title) ?? RunText.title(titles[slot.slot]) ?? String(localized: "Tab \(index + 1)")
        }
        for tab in runTabs(of: session) {
            if let slot = place(of: tab, in: session), names[slot] != nil { names[slot] = TabTitleFormatter.chipTitle(for: tab, usesSuggestedName: false) }
        }
        return names
    }

    /// The size of a Tab of the Project here, for those that aren't on screen.
    private func grid(for session: SessionRuntime) -> TerminalGrid? {
        let tabs = runTabs(of: session)
        return (tabs.first { $0.id == session.tree.focusedPane.activeTabID } ?? tabs.first).flatMap { grid(for: $0.id) }
    }

    // MARK: - Its sheets

    private func ask(_ id: UUID, about run: RunStatus, _ approval: RunCommandApproval, obstacle: RunCommandApproval.Obstacle?, mayHaveRun: Bool) {
        withdrawStartingSheet(id)
        // The user can take their time, and an Open doesn't wait for that.
        projectRunTurns.leave(id)
        guard let pending = pendingStartsAgain[id], let window = windowOwning(sessionID: pending.sessionID) else {
            finish(id, with: .cancelled)
            return
        }
        pendingStartsAgain[id]?.asked = approval
        let shown = session(id: pending.sessionID).map { session in Set(runTabs(of: session).compactMap { place(of: $0, in: session) }) } ?? []
        window.pendingStartsAgain.append(StartAgainRequest(
            id: UUID(), startID: id, projectName: pending.name, serverName: pending.server.name, tabCount: run.slots.count,
            unshownCount: run.slots.count { !shown.contains($0.slot) }, commandCount: approval.entries.count, rows: approval.rows(server: pending.server.name), obstacle: obstacle, mayHaveRun: mayHaveRun))
        if auxiliaryWindowIsKey { activateWindow(window) }
    }

    /// While the server takes its time, before the question and after it.
    private func showStartingSheetSoon(_ id: UUID, isStarting: Bool) {
        guard let pending = pendingStartsAgain[id] else { return }
        withdrawStartingSheet(id)
        pendingStartsAgain[id]?.openingSheet = openingSheet(id) { [weak self] in
            guard self?.pendingStartsAgain[id] != nil else { return nil }
            return isStarting
                ? String(localized: "Starting \u{201C}\(pending.name)\u{201D} again on \(pending.server.name)\u{2026}", comment: "A Project is being started again on a server; the arguments are the Project's and the server's name")
                : String(localized: "Asking \(pending.server.name) about \u{201C}\(pending.name)\u{201D}\u{2026}", comment: "Before the question that comes with End Project; the arguments are the server's and the Project's name")
        }
    }

    private func withdrawStartingSheet(_ id: UUID) {
        pendingStartsAgain[id]?.openingSheet?.cancel()
        pendingStartsAgain[id]?.openingSheet = nil
        removeOpeningSheet(of: id)
    }

    // MARK: - Its end

    private func finish(_ id: UUID, after outcome: ProjectRunOutcome) {
        guard let pending = pendingStartsAgain[id] else { return }
        noteSignIn(neededBy: outcome, on: pending.server)
        let project = projectStore.project(id: pending.key.projectID)
        switch outcome {
        case .running(let running) where running.startedHere || session(id: pending.sessionID).map { isOfThis(running.run, $0) } != false:
            finish(id, with: show(running, pending))
        case .running:
            // In its own layout.
            finish(id, with: project.map { .opensAsSaved(pending.key, onServer: placeToOpen($0, pending)) } ?? .attaches(pending.key))
        case .notRunning, .noRuns, .older, .watchOnly:
            if let project {
                finish(id, with: .opensAsSaved(pending.key, onServer: placeToOpen(project, pending)))
            } else if case .older = outcome {
                finish(id, with: .attaches(pending.key))
            } else if case .watchOnly(let terminals, _) = outcome, !terminals.isEmpty {
                finish(id, with: .attaches(pending.key))
            } else {
                finish(id, with: .failed(.notRunning(project: pending.name, server: pending.server.name, isSaved: false)))
            }
        case .cancelled:
            finish(id, with: .cancelled)
        default:
            switch outcome {
            // Some commands may have run, so the next one asks about them.
            case .unclear, .interrupted: noteUnclear(pending)
            default: if pending.isSent { unclearStartsAgain[pending.sessionID] = nil }
            }
            finish(id, with: ProjectRunProblem.ofStartAgain(
                outcome, project: pending.name, server: pending.server.name, hadEnded: pending.opener?.hadEnded == true, isSaved: project != nil)
                .map(StartAgainEnd.failed) ?? .cancelled)
        }
    }

    private func finish(_ id: UUID, with end: StartAgainEnd) {
        withdrawStartingSheet(id)
        projectRunTurns.leave(id)
        guard let pending = pendingStartsAgain.removeValue(forKey: id) else { return }
        pending.work?.cancel()
        // The Tabs say what became of it once the server answers.
        if case .failed = end { session(id: pending.sessionID)?.isRunCheckDue = true }
        remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
        logger.notice("start project \(pending.key.projectID, privacy: .public) again: \(end.logName, privacy: .public)")
        pending.completion?(end)
    }

    private func noteUnclear(_ pending: PendingStartAgain) {
        guard let run = session(id: pending.sessionID)?.run else { return }
        unclearStartsAgain[pending.sessionID] = run.runID
    }

    /// Nil when the saved Project opens on that server anyway.
    private func placeToOpen(_ project: Project, _ pending: PendingStartAgain) -> ProjectRemote? {
        guard !project.opensRemotely || project.remote?.serverKeyHash != pending.key.pin else { return nil }
        let session = session(id: pending.sessionID)
        return session?.remoteOverride ?? attachPlace(of: project, on: pending.server, folder: session?.runPlace?.folder)
    }

    // MARK: - Showing

    /// The Session shows `running`: each of its Tabs whose place has a terminal now gives way to a
    /// new Tab there, and a place without a Tab gets one. Everything else in it stays.
    private func show(_ running: ProjectRunning, _ pending: PendingStartAgain) -> StartAgainEnd {
        let (key, run, server) = (pending.key, running.run, pending.server)
        guard let session = session(id: pending.sessionID) else { return .failed(.notShown(server: server.name)) }
        unclearStartsAgain[session.id] = nil
        // An Open can have shown it meanwhile, and two Sessions would show the same terminals.
        for window in windows {
            guard let other = window.sessions.first(where: { $0 !== session && $0.run?.runID == run.id && $0.run?.pin == key.pin && showsRunningProject($0) }) else { continue }
            window.setSelectedSession(id: other.id)
            activateWindow(window)
            noteStartedAgain(SessionRun(pin: key.pin, projectID: key.projectID, runID: run.id))
            return .shown(note: nil)
        }
        let names = names(of: run, in: session)
        var tabs: [String: TabRuntime] = [:]
        for tab in runTabs(of: session) {
            guard let slot = place(of: tab, in: session) else { continue }
            tab.runSlot = slot
            if tabs[slot] == nil { tabs[slot] = tab }
        }
        let new = SessionRun(pin: key.pin, projectID: key.projectID, runID: run.id)
        session.run = new
        session.runSlots = [:]
        // It is an Open: every Tab comes back.
        session.runClosed = []
        session.showsWhatRuns = true
        session.isRunCheckDue = false
        noteProjectEnd(nil, in: session, pin: key.pin)
        let infos = Dictionary(running.terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for slot in run.slots where slot.visible && slot.terminal != nil {
            if let tab = tabs[slot.slot] {
                if tab.remote?.terminalID != slot.terminal { replaceRunTab(tab, on: server, with: slot) }
            } else {
                addTab(for: slot, info: slot.terminal.flatMap { infos[$0] }, to: session, pin: key.pin, watches: false)
            }
        }
        updateRemoteHomes()
        noteStartedAgain(new)
        logger.notice("session \(session.id, privacy: .public) shows run \(run.id, privacy: .public) now, started here \(running.startedHere, privacy: .public)")
        var notShown = RunAttachPlan.NotShown()
        notShown.hiddenFromThisMac = run.slots.count { !$0.visible && $0.state == .running }
        return .shown(note: ProjectRunProblem.notStarted(running.results, names: names, server: server.name)
            ?? .limitedView(notShown: notShown, watches: false, reason: nil, server: server.name))
    }

    /// `new` was opened in place of `old`, whose Project had ended. It gets the old one's position,
    /// and that one closes if it has nothing but ended Tabs of the Project. Not with a Reminder, or
    /// with a view Pane that the new one lacks: nobody asked to lose those.
    func takePlace(of oldID: UUID, by new: SessionRuntime) {
        guard featureFlags.projectRuns, new.id != oldID, let window = windowOwning(sessionID: oldID), let old = session(id: oldID),
              let run = old.run, new.projectID == run.projectID, new.run?.runID != run.runID, isRunOver(old) else { return }
        let ended = Set(runTabs(of: old).map(\.id))
        guard old.tree.allPanes.filter({ $0.kind == .terminal }).flatMap(\.tabs).allSatisfy({ ended.contains($0.id) }), old.reminder == nil else { return }
        var views = new.tree.allPanes.map(\.kind)
        for pane in old.tree.allPanes where pane.kind != .terminal {
            guard let index = views.firstIndex(of: pane.kind) else { return }
            views.remove(at: index)
        }
        logger.notice("session \(new.id, privacy: .public) takes the place of \(oldID, privacy: .public)")
        if window.sessions.contains(where: { $0 === new }) { window.replaceSession(oldID, with: new.id) } else { window.removeSession(id: oldID) }
    }
}

private extension StartAgainEnd {
    /// Never a name or a server's text.
    var logName: String {
        switch self {
        case .shown(let note): note == nil ? "shown" : "shown, with a note"
        case .cancelled: "cancelled"
        case .failed: "failed"
        case .opensAsSaved: "opens as saved"
        case .attaches: "attaches"
        }
    }
}
