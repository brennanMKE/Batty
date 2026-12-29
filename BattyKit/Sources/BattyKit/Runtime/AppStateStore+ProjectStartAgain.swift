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

/// The question of an Open on a lost Project that isn't saved as it ran: which of the two starts.
struct ProjectChangedRequest: Identifiable, Equatable {
    /// The question's own, a new one each time it is asked.
    let id: UUID
    let startID: UUID
    let projectName: String
    let serverName: String
    let tabCount: Int
    var hadCommands = true
    /// The Project ran without startup commands in its saved folder, and is saved with some.
    var ranWithoutCommands = false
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
    /// Of an Open: it runs, and no Session here had shown it.
    case runs(ProjectRunning)
    /// Of an Open: the user, or a `batty` call, wants the saved Project in place of the lost run.
    case startsAsSaved(lostRun: String, note: ProjectRunProblem?)
}

/// A Start Project Again from its request to its end.
struct PendingStartAgain {
    typealias Completion = (StartAgainEnd) -> Void

    /// What only an Open has (#1135 part 3). Its Start Again has the open's id.
    struct Opening {
        var fromCli: Bool
        /// Open Without Running.
        var withoutRunning: Bool
        /// The folders of the Project on this Mac, for a new Session.
        var folders: [String: FolderPresence]
        /// What the question which one starts was about, and what the user then chose Start Again for.
        var askedAbout: Difference?
        var agreed: Difference?
        /// This Mac there, once something runs that another one started.
        var device: DeviceInfo?
    }

    /// A lost run, and the saved Project that differs from it.
    struct Difference: Equatable {
        var runID: String
        var commands: RunCommandApproval
        var savedServer: String?
        var savedFolder: String?
        var savedCommands: String
    }

    var key: ProjectRunKey
    /// Nil for an Open without a Session of that run.
    var sessionID: UUID?
    var opening: Opening?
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

    /// The user answered its last question.
    var isAnswered = false
    /// Its question went away unanswered, since the Project ran by then. Until the user answers
    /// another one it shows what runs, and starts nothing.
    var isUnanswered = false
    /// The Session that shows it now, and whether this Mac started it.
    var shown: (sessionID: UUID, startedHere: Bool)?

    var isSent: Bool { opener?.firstSentAt != nil }
}

/// Start Project Again (#1135): after a restart of the server, all Tabs of a Project come back in
/// the Session that showed it. All of it is behind `FeatureFlags.projectRuns`, and only a click
/// leads here: neither a check of the Session nor the server's answer starts anything.
///
/// An Open of a Project that its server lost is a Start Project Again too, with or without a Session
/// here (`startAgain(_:on:project:folders:)`). It asks first which one starts when the saved Project isn't
/// what ran.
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
            if let window = windowAsking(id) { activateWindow(window) }
            completion?(.cancelled)
            return
        }
        let id = UUID()
        pendingStartsAgain[id] = PendingStartAgain(key: key, sessionID: sessionID, server: server, name: runningProjectName(of: session), completion: completion)
        logger.notice("start project \(key.projectID, privacy: .public) again on \(server.logLabel, privacy: .public) requested")
        startAgainTask = Task { await goOn(id, answer: nil) }
    }

    /// The Start Again of the open `openID`, whose server lost the Project, up to its question or its
    /// end. The open goes on in `finishOpen(_:_:_:)`.
    func startAgain(_ openID: UUID, on server: RemoteServerRef, project: Project, folders: [String: FolderPresence]) async {
        guard let open = pendingStartupOpens[openID] else { return }
        let key = ProjectRunKey(projectID: project.id, pin: server.pin)
        pendingStartsAgain[openID] = PendingStartAgain(
            key: key, opening: .init(fromCli: open.fromCli, withoutRunning: open.answer?.choice == .openWithoutRunning, folders: folders), server: server, name: project.name)
        logger.notice("open of project \(key.projectID, privacy: .public) finds it lost on \(server.logLabel, privacy: .public)")
        await goOn(openID, answer: nil)
    }

    /// The buttons of the question which one starts. A question that is no longer up is ignored.
    func resolveChangedProject(questionID: UUID, startsAsSaved: Bool) {
        guard let window = windows.first(where: { $0.pendingChangedProjects.contains { $0.id == questionID } }),
              let request = window.pendingChangedProjects.first(where: { $0.id == questionID }) else { return }
        window.pendingChangedProjects.removeAll { $0.id == questionID }
        guard let asked = pendingStartsAgain[request.startID]?.opening?.askedAbout else { return }
        noteAnswered(request.startID)
        logger.notice("changed project: starts as saved \(startsAsSaved, privacy: .public)")
        if startsAsSaved {
            finish(request.startID, with: .startsAsSaved(lostRun: asked.runID, note: nil))
        } else {
            pendingStartsAgain[request.startID]?.opening?.agreed = asked
            startAgainTask = Task { await goOn(request.startID, answer: nil) }
        }
    }

    /// Cancel, Escape, or the Window of the question closed.
    func cancelChangedProject(questionID: UUID) {
        guard let request = windows.lazy.flatMap(\.pendingChangedProjects).first(where: { $0.id == questionID }) else { return }
        cancelStartAgain(id: request.startID)
    }

    /// Whether the user has to answer a question of the open `openID`.
    func isAskingAboutStartAgain(_ openID: UUID) -> Bool { windowAsking(openID) != nil }

    func windowAsking(_ id: UUID) -> WindowRuntime? {
        windows.first { $0.pendingStartsAgain.contains { $0.startID == id } || $0.pendingChangedProjects.contains { $0.startID == id } }
    }

    private func withdrawQuestion(of id: UUID) {
        for window in windows {
            if window.pendingStartsAgain.contains(where: { $0.startID == id }) { window.pendingStartsAgain.removeAll { $0.startID == id } }
            if window.pendingChangedProjects.contains(where: { $0.startID == id }) { window.pendingChangedProjects.removeAll { $0.startID == id } }
        }
    }

    private func noteAnswered(_ id: UUID) {
        pendingStartsAgain[id]?.isAnswered = true
        pendingStartsAgain[id]?.isUnanswered = false
    }

    /// The Project runs again, so a question whether to start it is out of date. The server is asked,
    /// and that Start Again shows what runs. If nothing does by then, it asks again or ends: the user
    /// allowed nothing yet.
    func refreshQuestions(about key: ProjectRunKey) {
        for id in pendingStartsAgain.filter({ $0.value.key == key }).keys where windowAsking(id) != nil {
            withdrawQuestion(of: id)
            pendingStartsAgain[id]?.isUnanswered = true
            startAgainTask = Task { await goOn(id, answer: nil) }
        }
    }

    /// The question's buttons. A question that is no longer up is ignored.
    func confirmStartAgain(questionID: UUID, runsCommands: Bool) {
        guard let request = takeQuestion(questionID) else { return }
        logger.notice("start again confirmed, commands \(runsCommands, privacy: .public)")
        noteAnswered(request.startID)
        // What can't run was never offered.
        let runs = runsCommands && request.obstacle == nil
        startAgainTask = Task { await goOn(request.startID, answer: runs) }
    }

    /// Cancel, Escape, or the Window of the question closed.
    func cancelStartAgain(questionID: UUID) {
        guard let request = takeQuestion(questionID) else { return }
        finish(request.startID, with: .cancelled)
    }

    /// The Cancel of the sheet that waits for the server, or of the open. Nothing is sent after it. A
    /// start that was sent can't be taken back, so the user hears that it may have worked.
    func cancelStartAgain(id: UUID) {
        guard let pending = pendingStartsAgain[id] else { return }
        withdrawQuestion(of: id)
        guard pending.isSent else {
            finish(id, with: .cancelled)
            return
        }
        noteUnclear(pending)
        finish(id, with: .failed(pending.opening == nil ? .mayHaveStartedAgain(server: pending.server.name) : .mayStillStart(server: pending.server.name)))
    }

    /// Remote Terminals was turned off, a server unpaired, or the Session closed.
    func dropStaleStartsAgain() {
        for (id, pending) in pendingStartsAgain where !stillApplies(pending) { cancelStartAgain(id: id) }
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
            guard var pending = applying(id) else { return }
            if isStillEnding(outcome, pending.key) { outcome = .ending }
            if pending.opening != nil {
                if case .running(let running) = outcome { pending.sessionID = sessionOfEarlierRun(running.run, pending.key)?.id } else { pending.sessionID = opener.lostRun.flatMap { sessionOfEarlierRun($0, pending.key)?.id } }
                pendingStartsAgain[id]?.sessionID = pending.sessionID
                if case .running(let running) = outcome, !running.startedHere {
                    let device = await device(on: pending.server)
                    pendingStartsAgain[id]?.opening?.device = device
                    guard applying(id) != nil else { return }
                }
            }
            let session = pending.sessionID.flatMap { session(id: $0) }
            guard case .notRunning(isLost: true) = outcome, let run = opener.lostRun,
                  pending.opening != nil || session.map({ isOfThis(run, $0) }) == true || projectStore.project(id: pending.key.projectID) == nil else {
                if pending.isUnanswered, Self.leadsToAStart(outcome) { finish(id, with: .cancelled) } else { finish(id, after: outcome) }
                return
            }
            let approval = RunCommandApproval(run.slots, names: names(of: run, in: session))
            if let opening = pending.opening {
                guard let project = openedProject(of: id) else {
                    finish(id, after: .notRunning(isLost: false))
                    return
                }
                // A server that lets this Mac start nothing doesn't name the commands, and refuses the start.
                if mayEndProjects(on: pending.key.pin), !approval.isSaved(in: project, pin: pending.key.pin, runFolder: run.snapshot.folder, home: remoteServerHomes.home(pin: pending.key.pin)) {
                    let ranWithoutCommands = approval.isEmpty && project.opensRemotely && project.remote?.serverKeyHash == pending.key.pin
                        && RunCommandApproval.isSameFolder(project.remote?.rootPath, run.snapshot.folder, home: remoteServerHomes.home(pin: pending.key.pin))
                    if opening.fromCli || opening.withoutRunning {
                        guard !pending.isUnanswered else {
                            finish(id, with: .cancelled)
                            return
                        }
                        finish(id, with: .startsAsSaved(lostRun: run.id, note: .startedAsSaved(project: pending.name, server: pending.server.name, ranWithoutCommands: ranWithoutCommands)))
                        return
                    }
                    let difference = PendingStartAgain.Difference(
                        runID: run.id, commands: approval, savedServer: project.opensRemotely ? project.remote?.serverKeyHash : nil, savedFolder: project.remote?.rootPath,
                        savedCommands: project.runStartupCommandsOnOpen ? project.startupCommandsHash : "")
                    guard opening.agreed == difference else {
                        askWhichStarts(id, difference, tabCount: run.slots.count, ranWithoutCommands: ranWithoutCommands)
                        return
                    }
                }
            }
            let obstacle = approval.obstacle(pastes: opener.pastesCommands)
            let mayHaveRun = isLastStartUnclear(run, pending, session)
            let runsCommands: Bool
            if approval.isEmpty || pending.opening?.withoutRunning == true {
                if pending.isUnanswered {
                    finish(id, with: .cancelled)
                    return
                }
                runsCommands = false
            } else if let answer, pending.asked?.runsTheSame(as: approval) == true, !answer || obstacle == nil {
                runsCommands = answer
            } else if answer == nil, !pending.isUnanswered, obstacle == nil, !mayHaveRun, approval.isApproved(
                in: savedProject(pending.key, on: pending.server), pin: pending.key.pin, runFolder: run.snapshot.folder,
                home: remoteServerHomes.home(pin: pending.key.pin)) {
                runsCommands = true
            } else {
                ask(id, about: run, approval, obstacle: obstacle, mayHaveRun: mayHaveRun)
                return
            }
            if let program = pendingStartupOpens[id]?.program {
                let views = session == nil ? openedProject(of: id)?.layout.panes.count { $0.kind != .terminal } ?? 0 : 0
                guard countsForProgram(run.slots.count + views, program) else { return cancelProjectOpen(id: id) }
            }
            showStartingSheetSoon(id, isStarting: true)
            let (name, grid) = (pending.name, grid(for: session, program: pendingStartupOpens[id]?.program))
            outcome = await work(id) { await opener.startAgain(named: name, runsCommands: runsCommands, grid: grid) }
            remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
            // After a cancel the user has heard that it may have started.
            guard pendingStartsAgain[id] != nil else { return }
            if outcome == .startOver { continue }
            if pending.opening != nil, case .running(let running) = outcome, !running.startedHere {
                let device = await device(on: pending.server)
                pendingStartsAgain[id]?.opening?.device = device
                guard pendingStartsAgain[id] != nil else { return }
            }
            finish(id, after: outcome)
            return
        }
        finish(id, after: .startOver)
    }

    /// Whether `finish(_:after:)` would have the saved Project opened, which can start it.
    private static func leadsToAStart(_ outcome: ProjectRunOutcome) -> Bool {
        switch outcome {
        case .notRunning, .noRuns: true
        default: false
        }
    }

    /// The Project as the open `openID` opens it now: with its one-time server.
    private func openedProject(of openID: UUID) -> Project? {
        guard let open = pendingStartupOpens[openID], let project = projectStore.project(id: open.projectID) else { return nil }
        return Self.remoteOverride(open.requestedServer, for: project).map(project.opening(on:)) ?? project
    }

    /// Some start may have run the commands of `run`, and nobody could say so. Then approved ones are
    /// asked about too.
    private func isLastStartUnclear(_ run: RunStatus, _ pending: PendingStartAgain, _ session: SessionRuntime?) -> Bool {
        if unclearLostRuns[pending.key] == run.id || projectSentStarts[pending.key, at: .init(projectRunClock)] != nil { return true }
        guard let session, let unclear = unclearStartsAgain[session.id] else { return false }
        return unclear == session.run?.runID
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
        // An Open has asked for it, and a `batty` call never does.
        if pending.opening == nil, remoteSignInNeeded(pin: pending.key.pin) != nil {
            guard await signInIfAsked(on: pending.server, stillWanted: { pendingStartsAgain[id] != nil }) else {
                finish(id, with: .cancelled)
                return false
            }
        }
        guard pendingStartsAgain[id] != nil else { return false }
        // That of an Open is on its way, or up.
        if pendingStartupOpens[id]?.openingSheet == nil { showStartingSheetSoon(id, isStarting: false) }
        while await waitedForRunTurn(pending.key, id) {
            guard pendingStartsAgain[id] != nil else { return false }
        }
        await waitForRunPlaces(andArrangementOf: pending.key)
        return applying(id) != nil
    }

    /// Nil, and it is over, when the user cancelled, closed the Session or turned Remote Terminals off.
    private func applying(_ id: UUID) -> PendingStartAgain? {
        guard let pending = pendingStartsAgain[id] else { return nil }
        guard stillApplies(pending) else {
            cancelStartAgain(id: id)
            return nil
        }
        if endedProgramOpen(id) { return nil }
        return pending
    }

    private func isWanted(_ id: UUID) -> Bool { pendingStartsAgain[id].map(stillApplies) == true && programMayGoOn(id) }

    private func stillApplies(_ pending: PendingStartAgain) -> Bool {
        guard featureFlags.projectRuns, listedEndStillApplies(pin: pending.key.pin) else { return false }
        // An Open shows it in a new Session when that one closed.
        if pending.opening != nil { return true }
        return pending.sessionID.flatMap { session(id: $0) }.map { $0.run?.projectID == pending.key.projectID && $0.run?.pin == pending.key.pin } == true
    }

    /// The Session here that showed `run`, or the run that `run` brought back. An Open comes back to it.
    func sessionOfEarlierRun(_ run: RunStatus, _ key: ProjectRunKey) -> SessionRuntime? {
        windows.lazy.flatMap(\.sessions).first { session in
            session.projectID == key.projectID && session.run?.projectID == key.projectID && session.run?.pin == key.pin && !session.isEndingRun
                && self.heldRemoteLayout?.holds(sessionID: session.id) != true && self.isOfThis(run, session)
        }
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
    func names(of run: RunStatus, in session: SessionRuntime?) -> [String: String] {
        var names: [String: String] = [:]
        let titles = run.arrangement.flatMap(RunArrangement.init(decoding:))?.titles ?? [:]
        for (index, slot) in run.slots.enumerated() {
            names[slot.slot] = RunText.title(slot.title) ?? RunText.title(titles[slot.slot]) ?? String(localized: "Tab \(index + 1)")
        }
        guard let session else { return names }
        for tab in runTabs(of: session) {
            if let slot = place(of: tab, in: session), names[slot] != nil { names[slot] = TabTitleFormatter.chipTitle(for: tab, usesSuggestedName: false) }
        }
        return names
    }

    /// The size of a Tab of the Project here, for those that aren't on screen.
    private func grid(for session: SessionRuntime?, program: ProgramOpenOrigin?) -> TerminalGrid? {
        guard let session else {
            return projectWindow(for: program)?.selectedSession?.tree.focusedPane.activeTab?.terminal.surfaceSize.map { TerminalGrid(columns: $0.columns, rows: $0.rows) }
        }
        let tabs = runTabs(of: session)
        return (tabs.first { $0.id == session.tree.focusedPane.activeTabID } ?? tabs.first).flatMap { grid(for: $0.id) }
    }

    // MARK: - Its sheets

    private func ask(_ id: UUID, about run: RunStatus, _ approval: RunCommandApproval, obstacle: RunCommandApproval.Obstacle?, mayHaveRun: Bool) {
        withdrawStartingSheet(id)
        // The user can take their time, and an Open doesn't wait for that.
        projectRunTurns.leave(id)
        if endedInsteadOfAsking(obstacle == nil && !mayHaveRun ? .approval : .start, id) { return }
        guard let (pending, window) = windowForQuestion(of: id) else { return }
        pendingStartsAgain[id]?.asked = approval
        // Without a Session all of them come back in their places.
        let shown = pending.sessionID.flatMap { session(id: $0) }.map { session in Set(runTabs(of: session).compactMap { place(of: $0, in: session) }) } ?? Set(run.slots.map(\.slot))
        window.pendingStartsAgain.append(StartAgainRequest(
            id: UUID(), startID: id, projectName: pending.name, serverName: pending.server.name, tabCount: run.slots.count,
            unshownCount: run.slots.count { !shown.contains($0.slot) }, commandCount: approval.entries.count, rows: approval.rows(server: pending.server.name), obstacle: obstacle, mayHaveRun: mayHaveRun))
        if auxiliaryWindowIsKey || pending.opening?.fromCli == true { activateWindow(window) }
    }

    private func askWhichStarts(_ id: UUID, _ difference: PendingStartAgain.Difference, tabCount: Int, ranWithoutCommands: Bool) {
        withdrawStartingSheet(id)
        projectRunTurns.leave(id)
        if endedInsteadOfAsking(.start, id) { return }
        guard let (pending, window) = windowForQuestion(of: id) else { return }
        pendingStartsAgain[id]?.opening?.askedAbout = difference
        window.pendingChangedProjects.append(ProjectChangedRequest(
            id: UUID(), startID: id, projectName: pending.name, serverName: pending.server.name, tabCount: tabCount,
            hadCommands: !difference.commands.isEmpty, ranWithoutCommands: ranWithoutCommands))
        if auxiliaryWindowIsKey { activateWindow(window) }
    }

    /// Nil, and it is over, when nobody can be asked any more.
    private func windowForQuestion(of id: UUID) -> (PendingStartAgain, WindowRuntime)? {
        guard let pending = pendingStartsAgain[id] else { return nil }
        if let wouldAsk = pendingStartupOpens[id]?.endsInsteadOfAsking {
            wouldAsk()
            finish(id, with: .cancelled)
            return nil
        }
        let own = pending.sessionID.flatMap { windowOwning(sessionID: $0) }
        guard let window = own ?? (pending.opening == nil ? nil : defaultTargetWindow()) else {
            finish(id, with: .cancelled)
            return nil
        }
        return (pending, window)
    }

    /// While the server takes its time, before the question and after it.
    private func showStartingSheetSoon(_ id: UUID, isStarting: Bool) {
        guard let pending = pendingStartsAgain[id], pending.opening?.fromCli != true, pendingStartupOpens[id]?.program == nil else { return }
        withdrawStartingSheet(id)
        pendingStartsAgain[id]?.openingSheet = openingSheet(id) { [weak self] in
            guard self?.pendingStartsAgain[id] != nil else { return nil }
            if !isStarting, pending.opening != nil { return Self.openingTitle(pending.name, on: pending.server) }
            return isStarting
                ? String(localized: "Starting \u{201C}\(pending.name)\u{201D} again on \(pending.server.name)\u{2026}", comment: "A Project is being started again on a server; the arguments are the Project's and the server's name")
                : String(localized: "Asking \(pending.server.name) about \u{201C}\(pending.name)\u{201D}\u{2026}", comment: "Before the question that comes with End Project; the arguments are the server's and the Project's name")
        }
    }

    private func withdrawStartingSheet(_ id: UUID) {
        pendingStartsAgain[id]?.openingSheet?.cancel()
        pendingStartsAgain[id]?.openingSheet = nil
        // An Open's own has the same id.
        withdrawOpeningSheet(of: id)
    }

    // MARK: - Its end

    private func finish(_ id: UUID, after outcome: ProjectRunOutcome) {
        guard let pending = pendingStartsAgain[id] else { return }
        noteSignIn(neededBy: outcome, on: pending.server)
        if pending.opening != nil {
            if case .running(let running) = outcome {
                if endedProgramOpen(id) { return }
                guard countsForProgram(running.run.slots.count, pendingStartupOpens[id]?.program) else { return cancelProjectOpen(id: id) }
            }
        }
        let project = projectStore.project(id: pending.key.projectID)
        switch outcome {
        case .running(let running) where pending.opening != nil:
            let session = pending.sessionID.flatMap { session(id: $0) }.flatMap { isOfThis(running.run, $0) ? $0 : nil }
            finish(id, with: session == nil ? .runs(running) : show(running, id, pending))
        case .running(let running) where running.startedHere || pending.sessionID.flatMap { session(id: $0) }.map { isOfThis(running.run, $0) } != false:
            finish(id, with: show(running, id, pending))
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
            noteForProgram(outcome, openID: id)
            switch outcome {
            // Some commands may have run, so the next one asks about them.
            case .unclear, .interrupted: noteUnclear(pending)
            default:
                if pending.isSent {
                    if let id = pending.sessionID { unclearStartsAgain[id] = nil }
                    unclearLostRuns[pending.key] = nil
                }
            }
            finish(id, with: ProjectRunProblem.ofStartAgain(
                outcome, project: pending.name, server: pending.server.name, hadEnded: pending.opener?.hadEnded == true, isSaved: project != nil, isOpen: pending.opening != nil)
                .map(StartAgainEnd.failed) ?? .cancelled)
        }
    }

    private func finish(_ id: UUID, with end: StartAgainEnd) {
        withdrawStartingSheet(id)
        projectRunTurns.leave(id)
        guard let pending = pendingStartsAgain.removeValue(forKey: id) else { return }
        pending.work?.cancel()
        // The Tabs say what became of it once the server answers.
        if case .failed = end { pending.sessionID.flatMap { session(id: $0) }?.isRunCheckDue = true }
        remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
        logger.notice("start project \(pending.key.projectID, privacy: .public) again: \(end.logName, privacy: .public)")
        pending.completion?(end)
        if pending.opening != nil { finishOpen(id, pending, end) }
    }

    /// The open goes on, or ends, with what its Start Again came to.
    private func finishOpen(_ openID: UUID, _ pending: PendingStartAgain, _ end: StartAgainEnd) {
        guard pendingStartupOpens[openID] != nil else { return }
        if pending.isSent { pendingStartupOpens[openID]?.startSentTo = pending.server.name }
        switch end {
        case .shown(let note):
            guard let shown = pending.shown, let project = projectStore.project(id: pending.key.projectID),
                  let session = focusProjectSession(of: project, fromCli: pending.opening?.fromCli == true, program: pendingStartupOpens[openID]?.program, where: { $0.id == shown.sessionID }) else {
                endOpen(openID, with: .failure(ProjectOpenError.onServer(.notShown(server: pending.server.name))))
                return
            }
            endOpen(openID, with: .success(ProjectOpenResult(session: session, wasCreated: false, attached: !shown.startedHere, note: note)))
        case .cancelled:
            endOpen(openID, with: .failure(ProjectOpenError.cancelled))
        case .failed(let problem):
            endOpen(openID, with: .failure(ProjectOpenError.onServer(problem)))
        case .startsAsSaved(let lostRun, let note):
            pendingStartupOpens[openID]?.startsAsSaved = lostRun
            pendingStartupOpens[openID]?.changeNote = note
            goOnOpening(openID)
        case .runs(let running):
            guard let project = openedProject(of: openID), let opener = pending.opener else {
                endOpen(openID, with: .failure(ProjectOpenError.onServer(.notShown(server: pending.server.name))))
                return
            }
            let run = ProjectServerRun(pin: pending.key.pin, opener: opener, outcome: .running(running), device: pending.opening?.device)
            show(openID, run, pending.server, project: project, folders: pending.opening?.folders ?? [:])
        case .opensAsSaved, .attaches:
            goOnOpening(openID, looksAgainOn: pending.server)
        }
    }

    private func noteUnclear(_ pending: PendingStartAgain) {
        if let run = pending.opener?.lostRun { unclearLostRuns[pending.key] = run.id }
        guard let id = pending.sessionID, let run = session(id: id)?.run else { return }
        unclearStartsAgain[id] = run.runID
    }

    private func placeToOpen(_ project: Project, _ pending: PendingStartAgain) -> ProjectRemote {
        let session = pending.sessionID.flatMap { session(id: $0) }
        return session?.remoteOverride ?? attachPlace(of: project, on: pending.server, folder: session?.runPlace?.folder)
    }

    // MARK: - Showing

    /// The Session shows `running`, and the pending Start Again learns which one that is.
    private func show(_ running: ProjectRunning, _ id: UUID, _ pending: PendingStartAgain) -> StartAgainEnd {
        unclearLostRuns[pending.key] = nil
        guard let session = pending.sessionID.flatMap({ session(id: $0) }) else { return .failed(.notShown(server: pending.server.name)) }
        unclearStartsAgain[session.id] = nil
        // An Open can have shown it meanwhile, and two Sessions would show the same terminals.
        for window in windows {
            guard let other = window.sessions.first(where: { $0 !== session && $0.run?.runID == running.run.id && $0.run?.pin == pending.key.pin && showsRunningProject($0) }) else { continue }
            if pendingStartupOpens[id]?.program == nil {
                window.setSelectedSession(id: other.id)
                activateWindow(window)
            }
            pendingStartsAgain[id]?.shown = (other.id, running.startedHere)
            noteStartedAgain(SessionRun(pin: pending.key.pin, projectID: pending.key.projectID, runID: running.run.id))
            return .shown(note: nil)
        }
        pendingStartsAgain[id]?.shown = (session.id, running.startedHere)
        return .shown(note: bringBack(running, in: session, on: pending.server)
            ?? .limitedView(notShown: RunAttachPlan.NotShown(), watches: Self.watches(running.run, running.terminals, device: pending.opening?.device), reason: nil, server: pending.server.name))
    }

    /// `session`, whose places `running` has, shows it: each of its Tabs whose place has a terminal
    /// now gives way to a new Tab there, and a place without a Tab gets one. Everything else in it
    /// stays. Starts nothing. The result is what the user should know.
    func bringBack(_ running: ProjectRunning, in session: SessionRuntime, on server: RemoteServerRef) -> ProjectRunProblem? {
        guard let old = session.run else { return nil }
        let run = running.run, names = names(of: running.run, in: session)
        var tabs: [String: TabRuntime] = [:]
        for tab in runTabs(of: session) {
            guard let slot = place(of: tab, in: session) else { continue }
            tab.runSlot = slot
            if tabs[slot] == nil { tabs[slot] = tab }
        }
        let new = SessionRun(pin: old.pin, projectID: old.projectID, runID: run.id)
        session.run = new
        session.runSlots = [:]
        // It is an Open: every Tab comes back.
        session.runClosed = []
        session.showsWhatRuns = true
        session.isRunCheckDue = false
        noteProjectEnd(nil, in: session, pin: old.pin)
        let infos = Dictionary(running.terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A place without a terminal keeps the ended Tab that it has here, with Restart.
        let errors = ProjectRunProblem.errors(of: running.results)
        let arrangement = run.arrangement.flatMap(RunArrangement.init(decoding:))
        let arranged = Set(arrangement?.root.leaves.flatMap(\.slots) ?? []).union(errors.keys)
        for slot in run.slots where slot.visible {
            if let tab = tabs[slot.slot] {
                if slot.terminal != nil, tab.remote?.terminalID != slot.terminal { replaceRunTab(tab, on: server, with: slot) }
            } else if slot.terminal != nil || (slot.state == .empty && arranged.contains(slot.slot)) {
                addTab(for: slot, info: slot.terminal.flatMap { infos[$0] }, origins: arrangement?.origins ?? [:], places: run.slots, to: session, pin: old.pin, watches: false, notStarted: errors[slot.slot])
            }
        }
        updateRemoteHomes()
        followArrangement(of: session)
        noteStartedAgain(new)
        logger.notice("session \(session.id, privacy: .public) shows run \(run.id, privacy: .public) now, started here \(running.startedHere, privacy: .public)")
        var notShown = RunAttachPlan.NotShown()
        notShown.hiddenFromThisMac = run.slots.count { !$0.visible && $0.state == .running }
        return ProjectRunProblem.notStarted(running.results, names: names, server: server.name)
            ?? .limitedView(notShown: notShown, watches: false, reason: nil, server: server.name)
    }

    // MARK: - The old Session's place

    /// `new` was just opened for a Project whose earlier run is over. It takes the place of the
    /// Sessions that showed that one, so that no two of one Project are beside each other.
    ///
    /// `alive` are the terminals that the server says still run, when it said so of all of them. A Tab
    /// that lost its server a moment ago doesn't know yet that its terminal is gone.
    ///
    /// `fromCli`: a script opened it, so the user can't have known that an old Session goes. One with
    /// Tabs, names or backgrounds that aren't saved stays then.
    func takeOldPlaces(by new: SessionRuntime, alive: Set<String>? = nil, fromCli: Bool = false) {
        guard featureFlags.projectRuns, let projectID = new.projectID else { return }
        for old in windows.flatMap(\.sessions) where old !== new && old.projectID == projectID && !(fromCli && hasUnsavedTabs(old)) {
            takePlace(of: old, by: new, alive: alive)
        }
    }

    /// Whether the user opened, named or gave a background to a Tab of the running Project, or gave a
    /// Pane one, and the saved Project doesn't have it. In doubt yes.
    private func hasUnsavedTabs(_ session: SessionRuntime) -> Bool {
        guard let id = session.projectID, let base = session.projectBase(for: id) ?? projectStore.project(id: id) else { return true }
        let names = Set(base.layout.panes.flatMap(\.tabs).compactMap { RunText.title($0.title) })
        // Each of these was given to one Pane or Tab. After an attach only the base knows them.
        var looks = base.layout.backgroundEntries
        func isGiven(_ own: TerminalBackgroundSettings?, _ seed: ProjectBackgroundSeed?, pending: ProjectTabImage?, arrived: [ProjectTabImage: String]) -> Bool {
            guard let own else { return false }
            let known = looks.firstIndex { look in
                if look.background == own { return true }
                guard let image = look.image, look.background?.withImagePath(nil) == own.withImagePath(nil) else { return false }
                return own.imagePath == nil ? pending == image : arrived[image] == own.imagePath
            }
            if let known { looks.remove(at: known) }
            return own != seed?.value && (seed != nil || known == nil)
        }
        for pane in session.tree.allPanes where isGiven(pane.backgroundOverride, pane.projectBackgroundSeed, pending: pane.pendingImage, arrived: pane.arrivedImages) { return true }
        return runTabs(of: session).contains { tab in
            tab.isAddedToRun || isGiven(tab.backgroundOverride, tab.projectBackgroundSeed, pending: tab.pendingTabImage, arrived: tab.arrivedImages)
                || RunText.title(tab.titleOverride).map { !names.contains($0) } == true
        }
    }

    /// `new` gets the old Session's position, with the name and look that the user gave that one, and
    /// the old one closes. Only if it has nothing but ended Tabs of the Project: with another Tab, a
    /// Reminder, or a view Pane that the new one lacks it stays, since nobody asked to lose those.
    private func takePlace(of old: SessionRuntime, by new: SessionRuntime, alive: Set<String>?) {
        guard let window = windowOwning(sessionID: old.id), let run = old.run, run.projectID == new.projectID, new.run?.runID != run.runID,
              run.pin == new.run?.pin ?? new.runPlace?.pin ?? new.remoteHome?.server.pin,
              !old.isEndingRun, heldRemoteLayout?.holds(sessionID: old.id) != true, isRunOver(old) || isGone(old, alive: alive) else { return }
        // Its Window would close with it.
        guard window.sessions.count > 1 else { return }
        let ended = Set(runTabs(of: old).map(\.id))
        guard old.tree.allPanes.filter({ $0.kind == .terminal }).flatMap(\.tabs).allSatisfy({ ended.contains($0.id) }),
              old.reminder == nil, !firedReminders.items.contains(where: { $0.sessionID == old.id }) else { return }
        var views = new.tree.allPanes.map(\.kind)
        for pane in old.tree.allPanes where pane.kind != .terminal {
            guard let index = views.firstIndex(of: pane.kind) else { return }
            views.remove(at: index)
        }
        guard takeLook(of: old, to: new) else { return }
        logger.notice("session \(new.id, privacy: .public) takes the place of \(old.id, privacy: .public)")
        if window.sessions.contains(where: { $0 === new }) { window.replaceSession(old.id, with: new.id) } else { window.removeSession(id: old.id) }
    }

    private func isGone(_ old: SessionRuntime, alive: Set<String>?) -> Bool {
        guard let alive else { return false }
        return runTabs(of: old).allSatisfy { tab in tab.remote?.terminalID.map { !alive.contains($0) } == true }
    }

    /// What the user changed in `old` since it was opened: its name, color, Theme, background and mute.
    /// An Update finds it in `new` as it did there. False when nobody can say what was changed.
    private func takeLook(of old: SessionRuntime, to new: SessionRuntime) -> Bool {
        guard let id = old.projectID, let base = old.projectBase(for: id) ?? projectStore.project(id: id), let window = windowOwning(sessionID: new.id) else { return false }
        if old.title != base.name, new.title != old.title { new.title = old.title }
        if old.colorIndex != base.color.rawValue { window.setSessionColor(id: new.id, to: old.colorIndex) }
        if old.notificationsMuted != base.notificationsMuted { new.notificationsMuted = old.notificationsMuted }
        if !old.pendingProjectImage, old.backgroundOverride != base.background.map(projectBackgrounds.checked)?.settings { new.setBackgroundOverride(old.backgroundOverride) }
        if old.themeOverride != base.theme, new.themeOverride != old.themeOverride {
            new.themeOverride = old.themeOverride
            applyActiveSessionTheme(for: new)
        }
        return true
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
        case .runs: "runs"
        case .startsAsSaved: "starts as saved"
        }
    }
}
