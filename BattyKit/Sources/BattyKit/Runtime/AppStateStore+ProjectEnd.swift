// AppStateStore+ProjectEnd.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectEnd")

/// The question before a running Project ends.
struct EndProjectRequest: Identifiable, Equatable {
    /// The question's own, a new one each time it is asked.
    let id: UUID
    let endID: UUID
    let summary: ProjectEndSummary
    let reason: ProjectEndReason
}

/// An End Project from its request until what it ended is gone.
struct PendingProjectEnd {
    typealias Completion = (ProjectRunProblem?) -> Void

    var key: ProjectRunKey
    var sessionID: UUID?
    var name: String
    var server: RemoteServerRef
    var state: ProjectRunEndState
    /// Runs once, with what the user has to know.
    var completion: Completion?
    var openingSheet: Task<Void, Never>?
    var look: Task<ProjectRunOutcome, Never>?
    /// The user stopped waiting after the End was sent. It goes on, and shows nothing.
    var isUnwatched = false
}

/// The terminals of an End that Batty stopped following while some may still run.
struct LeftProjectEnd {
    var terminals: Set<String>
    /// When they were first seen to run without their run, on `projectRunClock`.
    var seenGoingAt: Duration?
}

/// End Project (#1022): ends what runs of a Project on a server, after a
/// question that names it. All of it is behind `FeatureFlags.projectRuns`.
///
/// `ProjectRunEndState` decides what is sent; the End is sent here and nowhere
/// else. The turn (`projectRunTurns`) is kept until the server lists nothing of
/// it as running, so that an Open right after it doesn't take in terminals that
/// are being ended.
extension AppStateStore {
    /// Asks the server what runs, then the user. A second request for the same
    /// Project brings the question forward. Call from an event handler.
    func requestEndProject(_ key: ProjectRunKey, from sessionID: UUID? = nil, completion: PendingProjectEnd.Completion? = nil) {
        if let (id, pending) = pendingProjectEnds.first(where: { $0.value.key == key }) {
            if pending.state.isFinished {
                // What it ended isn't gone yet.
                completion?(.ofEnd(.ending, project: pending.name, server: pending.server.name))
                return
            }
            if pending.isUnwatched {
                pendingProjectEnds[id]?.isUnwatched = false
                pendingProjectEnds[id]?.completion = completion
                showEndingSheetSoon(id)
            }
            if let window = windows.first(where: { $0.pendingProjectEnds.contains { $0.endID == id } }) { activateWindow(window) }
            return
        }
        guard featureFlags.projectRuns, listedEndStillApplies(pin: key.pin),
              let server = remoteServerDirectory.servers.first(where: { $0.pin == key.pin }) else {
            completion?(nil)
            return
        }
        let id = UUID()
        let (state, step) = ProjectRunEndState.begin()
        let shown = sessionID.flatMap { session(id: $0) }.map { runningProjectName(of: $0) }
        let name = shown ?? projectStore.project(id: key.projectID)?.name
            ?? runningProjects.server(key.pin)?.rows.first { $0.id == key }?.look.name ?? RunningProjectLook.unnamed
        pendingProjectEnds[id] = PendingProjectEnd(key: key, sessionID: sessionID, name: name, server: server, state: state, completion: completion)
        logger.notice("end project \(key.projectID, privacy: .public) on \(server.logLabel, privacy: .public) requested")
        projectEndTask = Task { await goOn(id, with: step) }
    }

    /// The question's End button. A question that is no longer up is ignored.
    func confirmProjectEnd(questionID: UUID) {
        guard let (id, step) = answer(questionID, with: true) else { return }
        logger.notice("end project confirmed")
        projectEndTask = Task { await goOn(id, with: step) }
    }

    /// Cancel, Escape, or the Window of the question closed.
    func cancelProjectEnd(questionID: UUID) {
        guard let (id, step) = answer(questionID, with: false), case .done(let outcome) = step else { return }
        finish(id, with: outcome)
    }

    /// The Cancel of the sheet that waits for the server. Nothing is sent after
    /// it. An End that was sent already can't be taken back, so the user hears
    /// that it may have worked.
    func cancelProjectEnd(id: UUID) {
        // Once the outcome is known, the turn is kept until the terminals are gone.
        guard let pending = pendingProjectEnds[id], !pending.state.isFinished else { return }
        guard pending.state.mayHaveEnded else {
            finish(id, with: .cancelled)
            return
        }
        withdrawEndSheet(id)
        pendingProjectEnds[id]?.isUnwatched = true
        tell(id, .unclear)
    }

    /// Remote Terminals was turned off, or a server unpaired.
    func dropStaleProjectEnds() {
        for request in windows.flatMap(\.pendingProjectEnds) {
            guard let pin = pendingProjectEnds[request.endID]?.key.pin, !listedEndStillApplies(pin: pin) else { continue }
            cancelProjectEnd(questionID: request.id)
        }
    }

    /// Takes the question down and says what follows. Nil when it isn't up.
    private func answer(_ questionID: UUID, with yes: Bool) -> (UUID, ProjectRunEndStep)? {
        guard let window = windows.first(where: { $0.pendingProjectEnds.contains { $0.id == questionID } }),
              let request = window.pendingProjectEnds.first(where: { $0.id == questionID }) else { return nil }
        window.pendingProjectEnds.removeAll { $0.id == questionID }
        guard let step = pendingProjectEnds[request.endID]?.state.next(.confirmed(yes)) else { return nil }
        return (request.endID, step)
    }

    // MARK: - The steps

    /// Up to the next question to the user, or to the end.
    private func goOn(_ id: UUID, with first: ProjectRunEndStep) async {
        guard await enter(id) else { return }
        var step = first
        while let pending = pendingProjectEnds[id] {
            switch step {
            case .done(.ended(let ended)):
                let beside = pending.state.besideTheRun
                close(ended, of: pending.key, isAll: true, besides: Set(beside.map(\.terminal)))
                if !beside.isEmpty { tell(id, .partly(ended, .init(count: beside.count, names: beside.map(\.name), mayNotEnd: true))) }
                await clearUp(id, ended, remaining: nil)
                return
            case .done(.partly(let ended, let remaining)):
                close(ended, of: pending.key, isAll: false)
                await clearUp(id, ended, remaining: remaining)
                return
            case .done(let outcome):
                finish(id, with: outcome)
                return
            case .ask(.confirm(let reason)):
                show(reason, id)
                return
            case .ask(let question):
                guard endStillApplies(pending), !windows.isEmpty else {
                    finish(id, with: pending.state.stopped)
                    return
                }
                let answer = await answer(to: question, id, pending)
                // Cancelled meanwhile. Nothing more is sent.
                guard let next = pendingProjectEnds[id]?.state.next(answer) else { return }
                step = next
            }
        }
    }

    /// The sign-in, if the server needs one, and the turn. False when it is over.
    private func enter(_ id: UUID) async -> Bool {
        guard let pending = pendingProjectEnds[id] else { return false }
        if remoteSignInNeeded(pin: pending.key.pin) != nil {
            guard await signInIfAsked(on: pending.server, stillWanted: { pendingProjectEnds[id] != nil }) else {
                finish(id, with: .cancelled)
                return false
            }
        }
        guard pendingProjectEnds[id] != nil else { return false }
        showEndingSheetSoon(id)
        while await waitedForRunTurn(pending.key, id) {
            guard pendingProjectEnds[id] != nil else { return false }
        }
        await waitForRunPlaces()
        return pendingProjectEnds[id] != nil
    }

    private func endStillApplies(_ pending: PendingProjectEnd) -> Bool { featureFlags.projectRuns && listedEndStillApplies(pin: pending.key.pin) }

    private func answer(to question: ProjectRunEndStep.Question, _ id: UUID, _ pending: PendingProjectEnd) async -> ProjectRunEndStep.Answer {
        let (target, projectID) = (pending.server.target, pending.key.projectID.uuidString.lowercased())
        switch question {
        case .look, .confirm:
            return await look(id, pending)
        case .check, .read:
            return .run(await askAboutRuns(.run(target, projectID: projectID)).flatMap { if case .run(let run) = $0 { .success(run) } else { .failure(.other("unexpected reply")) } })
        case .end(let run, let revision):
            // Before anything is awaited, so that a Cancel from now on knows that it was sent.
            noteEnding(id, pending)
            logger.notice("end project \(projectID, privacy: .public) on \(pending.server.logLabel, privacy: .public): sending, members \(revision, privacy: .public)")
            // Always with its run, without asking whether the server knows that: an older one ignores
            // it, and a server that didn't answer that question would lose the guard.
            let reply = await askAboutRuns(.runEnd(target, projectID: projectID, membersRevision: revision, run: run), limit: ProjectRunOpener.startLimit)
            remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
            return .ended(reply.flatMap { if case .runEnded(let ended) = $0 { .success(ended) } else { .failure(.other("unexpected reply")) } })
        case .wait:
            await projectRunClock.sleep(for: ProjectRunOpener.pollInterval)
            return .waited
        }
    }

    private func look(_ id: UUID, _ pending: PendingProjectEnd) async -> ProjectRunEndStep.Answer {
        let opener = runOpener(pending.key.projectID, on: pending.server)
        let task = Task { await opener.look() }
        pendingProjectEnds[id]?.look = task
        let outcome = await task.value
        pendingProjectEnds[id]?.look = nil
        noteSignIn(neededBy: outcome, on: pending.server)
        // Nothing was sent for this one yet, so an earlier End has them.
        if !pending.state.mayHaveEnded, isStillEnding(outcome, pending.key) { return .looked(.ending, nil) }
        guard case .running(let running) = outcome, let device = await device(on: pending.server) else { return .looked(outcome, nil) }
        var own = ProjectEndSummary.Own()
        for tab in remoteTabs() where tab.remote?.server.pin == pending.key.pin {
            guard let remote = tab.remote, let terminalID = remote.terminalID, case .live(let role) = remote.connection else { continue }
            if role == .controller { own.controlled.insert(terminalID) } else { own.watching[terminalID, default: 0] += 1 }
        }
        var summary = ProjectEndSummary.make(
            run: running.run, terminals: running.terminals, notJoined: running.notJoined,
            rights: .init(keyHash: device.keyHash, permissions: RemoteDevicePermissions(names: device.permissions)), own: own,
            project: pending.name, server: pending.server.name)
        if let session = pending.sessionID.flatMap({ session(id: $0) }) {
            // Those beside the run have no part in whether it ends.
            let isAll = !summary.staying.contains { $0.slot != nil } && summary.hidden == 0
            let besides = Set(summary.staying.map(\.terminal))
            let gone = Set(tabs(of: session, thatShow: summary.ids, ofRun: isAll ? summary.runID : nil, besides: besides).map(\.id))
            summary.otherTabs = terminalTabs(of: session).count { !gone.contains($0.id) }
        }
        return .looked(outcome, summary)
    }

    // MARK: - Its sheets

    private func show(_ reason: ProjectEndReason, _ id: UUID) {
        withdrawEndSheet(id)
        // The user can take their time, and an Open doesn't wait for that.
        projectRunTurns.leave(id)
        guard let pending = pendingProjectEnds[id], let summary = pending.state.shown, !pending.isUnwatched,
              let window = pending.sessionID.flatMap({ windowOwning(sessionID: $0) }) ?? defaultTargetWindow() else {
            finish(id, with: .cancelled)
            return
        }
        setEnding(false, pending.key)
        window.pendingProjectEnds.append(EndProjectRequest(id: UUID(), endID: id, summary: summary, reason: reason))
        if auxiliaryWindowIsKey { activateWindow(window) }
    }

    /// While the server takes its time, before the question and after it.
    private func showEndingSheetSoon(_ id: UUID) {
        guard let pending = pendingProjectEnds[id] else { return }
        withdrawEndSheet(id)
        pendingProjectEnds[id]?.openingSheet = openingSheet(id) { [weak self] in
            guard let now = self?.pendingProjectEnds[id], !now.isUnwatched else { return nil }
            return now.state.mayHaveEnded
                ? String(localized: "Ending \u{201C}\(pending.name)\u{201D} on \(pending.server.name)\u{2026}", comment: "A Project is being ended on a server; the arguments are the Project's and the server's name")
                : String(localized: "Asking \(pending.server.name) about \u{201C}\(pending.name)\u{201D}\u{2026}", comment: "Before the question that comes with End Project; the arguments are the server's and the Project's name")
        }
    }

    private func withdrawEndSheet(_ id: UUID) {
        pendingProjectEnds[id]?.openingSheet?.cancel()
        pendingProjectEnds[id]?.openingSheet = nil
        removeOpeningSheet(of: id)
    }

    // MARK: - What it changes here

    private func noteEnding(_ id: UUID, _ pending: PendingProjectEnd) {
        setEnding(true, pending.key)
        showEndingSheetSoon(id)
    }

    private func setEnding(_ isEnding: Bool, _ key: ProjectRunKey) {
        for session in sessions(on: key) { session.isEndingRun = isEnding }
    }

    private func sessions(on key: ProjectRunKey) -> [SessionRuntime] {
        windows.flatMap(\.sessions).filter { $0.run?.pin == key.pin && $0.run?.projectID == key.projectID }
    }

    private func terminalTabs(of session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }

    /// The Tabs of `session` on `terminals`, or on any terminal of `runID` when
    /// the Session shows that run. Never those on `besides`, which run on.
    private func tabs(of session: SessionRuntime, thatShow terminals: Set<String>, ofRun runID: String?, besides: Set<String> = []) -> [TabRuntime] {
        let isShown = runID != nil && session.run?.runID == runID
        return runTabs(of: session).filter { tab in
            guard let terminal = tab.remote?.terminalID ?? tab.remoteBridge?.snapshot.terminalID else { return isShown }
            return terminals.contains(terminal) || (isShown && !besides.contains(terminal))
        }
    }

    /// Closes the Tabs of what the server ended, and the Session when no other
    /// terminal Tab is in it. `isAll`: nothing of the Project is left.
    private func close(_ ended: ProjectRunEnded, of key: ProjectRunKey, isAll: Bool, besides: Set<String> = []) {
        let terminals = Set(ended.terminals.keys)
        for session in sessions(on: key) {
            defer { session.isEndingRun = false }
            let gone = Set(tabs(of: session, thatShow: terminals, ofRun: isAll ? ended.runID : nil, besides: besides).map(\.id))
            guard let window = windowOwning(sessionID: session.id) else { continue }
            // Their terminals are gone, so there is nothing to reconnect.
            remoteTabsClosingUnrecorded.formUnion(gone)
            defer { remoteTabsClosingUnrecorded.subtract(gone) }
            if isAll, session.run?.runID == ended.runID { session.endedRunID = ended.runID }
            if !gone.isEmpty, terminalTabs(of: session).allSatisfy({ gone.contains($0.id) }) {
                logger.notice("end project: closing session \(session.id, privacy: .public)")
                window.removeSession(id: session.id)
            } else {
                for tab in gone { window.closeTab(id: tab) }
            }
        }
        if isAll { runningProjects.remove(key) }
    }

    /// Waits until the server lists nothing of `ended` as running, then forgets
    /// it there, as `batty remote terminate` does. With `remaining`, the run
    /// goes on, and what ended gives up its place in it.
    private func clearUp(_ id: UUID, _ ended: ProjectRunEnded, remaining: ProjectRunEndOutcome.Remaining?) async {
        withdrawEndSheet(id)
        guard let pending = pendingProjectEnds[id] else { return }
        if let remaining { tell(id, .partly(ended, remaining)) }
        let target = pending.server.target
        var left = Set(ended.terminals.keys)
        var isKnown = false
        for attempt in 1...Self.remoteForgetAttempts where !left.isEmpty && endStillApplies(pending) {
            if case .success(.terminals(let list)) = await askAboutRuns(.terminals(target, labels: [:])) {
                isKnown = true
                left.formIntersection(list.filter { $0.state == .running }.map(\.id))
            }
            if !left.isEmpty, attempt < Self.remoteForgetAttempts { await remoteForgetClock.sleep(for: Self.remoteForgetRetryInterval) }
        }
        if isKnown {
            let gone = Set(ended.terminals.keys).subtracting(left)
            if remaining != nil { await removePlaces(of: gone, pending, runID: ended.runID) }
            for terminal in gone.sorted() where endStillApplies(pending) { _ = await askAboutRuns(.forget(target, id: terminal)) }
            remoteTerminalRegistry.noteChanged(pin: pending.key.pin)
        }
        if !left.isEmpty, remaining == nil { leftProjectEnds[pending.key] = LeftProjectEnd(terminals: left) }
        if isKnown, !left.isEmpty, remaining == nil {
            logger.notice("end project: \(left.count, privacy: .public) terminals still run")
            tell(id, .notEndedYet(ended.terminals.filter { left.contains($0.key) }.map(\.value).sorted(), server: pending.server.name))
        }
        finish(id, with: .ended(ended))
    }

    private func removePlaces(of terminals: Set<String>, _ pending: PendingProjectEnd, runID: String) async {
        let (target, projectID) = (pending.server.target, pending.key.projectID.uuidString.lowercased())
        guard endStillApplies(pending), case .success(.run(let run)) = await askAboutRuns(.run(target, projectID: projectID)), run.id == runID else { return }
        for slot in run.slots where slot.terminal.map(terminals.contains) == true && [.exited, .lost].contains(slot.state) && endStillApplies(pending) {
            _ = await askAboutRuns(.runRemoveSlot(target, projectID: projectID, slot: slot.slot))
        }
    }

    // MARK: - What an End may have left

    /// The server signals the terminals and needs up to four seconds. Longer, since its list can be late.
    static let leftEndLimit: Duration = .seconds(30)

    /// Whether what a look found are terminals on their way out: the run is over, and they were
    /// those of an End that Batty stopped following. An Open would take them into a new run.
    /// The look itself has waited for them (`ProjectRunOpenState.mostEndWaits`), as for any End.
    func isStillEnding(_ outcome: ProjectRunOutcome, _ key: ProjectRunKey) -> Bool {
        guard let left = leftProjectEnds[key] else { return false }
        let running: [TerminalInfo]
        switch outcome {
        case .older(let terminals), .watchOnly(let terminals, _): running = terminals
        case .notRunning:
            leftProjectEnds[key] = nil
            return false
        default: return false
        }
        guard running.contains(where: { left.terminals.contains($0.id) }) else { return false }
        let since = left.seenGoingAt ?? projectRunClock.uptime
        leftProjectEnds[key]?.seenGoingAt = since
        guard projectRunClock.uptime < since + Self.leftEndLimit else {
            // They stay: the server lost the run, and nothing ends them.
            leftProjectEnds[key] = nil
            return false
        }
        logger.notice("project \(key.projectID, privacy: .public): its terminals are still ending")
        return true
    }

    // MARK: - Its end

    private func tell(_ id: UUID, _ outcome: ProjectRunEndOutcome) {
        guard let pending = pendingProjectEnds[id] else { return }
        tell(id, ProjectRunProblem.ofEnd(outcome, project: pending.name, server: pending.server.name))
    }

    private func tell(_ id: UUID, _ problem: ProjectRunProblem?) {
        guard let completion = pendingProjectEnds[id]?.completion else { return }
        pendingProjectEnds[id]?.completion = nil
        completion(problem)
    }

    private func finish(_ id: UUID, with outcome: ProjectRunEndOutcome) {
        withdrawEndSheet(id)
        guard let pending = pendingProjectEnds[id] else { return }
        logger.notice("end project \(pending.key.projectID, privacy: .public): \(outcome.logName, privacy: .public)")
        if case .failed(let why) = outcome { noteSignIn(neededBy: why, on: pending.server) }
        if case .notRunning = outcome { runningProjects.remove(pending.key) }
        if outcome == .unclear || pending.state.isUnanswered && outcome == .cancelled { leftProjectEnds[pending.key] = LeftProjectEnd(terminals: pending.state.sentFor) }
        setEnding(false, pending.key)
        pending.look?.cancel()
        projectRunTurns.leave(id)
        pendingProjectEnds[id] = nil
        pending.completion?(ProjectRunProblem.ofEnd(outcome, project: pending.name, server: pending.server.name))
    }
}

private extension ProjectRunEndOutcome {
    /// Never a name or a server's text.
    nonisolated var logName: String {
        switch self {
        case .ended(let ended): "\(ended.terminals.count) terminals told to end"
        case .partly(let ended, let remaining): "\(ended.terminals.count) terminals told to end, \(remaining.count) remain"
        case .notRunning: "not running"
        case .withoutRun: "no run"
        case .mayNotEnd: "may not end"
        case .ending: "ending already"
        case .unclear: "unclear"
        case .cancelled: "cancelled"
        case .failed(let why): "failed: \(why.logName)"
        }
    }
}
