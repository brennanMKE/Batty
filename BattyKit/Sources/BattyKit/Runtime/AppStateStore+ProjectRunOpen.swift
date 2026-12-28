// AppStateStore+ProjectRunOpen.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectRunOpen")

/// The small sheet of an open that waits for its server.
public struct ProjectOpeningRequest: Identifiable, Sendable, Equatable {
    /// The open's own id.
    public let id: UUID
    public let title: String
}

/// What an open learned from the Project's server. Good until a question to
/// the user: it is asked again after that.
struct ProjectServerRun {
    /// The server's.
    var pin: String
    var opener: ProjectRunOpener
    var outcome: ProjectRunOutcome
    /// This Mac there, for what it may control. Nil when nothing runs that
    /// this matters for, or when the server didn't say.
    var device: DeviceInfo?
}

/// One Project on one server.
nonisolated struct ProjectRunKey: Hashable, Sendable {
    var projectID: UUID
    var pin: String
}

/// Opens, attaches and Ends that wait for another one of the same Project on
/// the same server.
struct ProjectRunTurns {
    private struct Waiter {
        var key: ProjectRunKey
        var openID: UUID
        var continuation: CheckedContinuation<Void, Never>
    }

    private var holders: [ProjectRunKey: UUID] = [:]
    private var waiters: [Waiter] = []

    var waitingCount: Int { waiters.count }

    /// False when another open has the turn. An open has one turn at most: one
    /// whose Project moved to another server gives up the first, or two such
    /// opens could wait for each other.
    mutating func take(_ key: ProjectRunKey, for openID: UUID) -> Bool {
        if holders.contains(where: { $0.value == openID && $0.key != key }) { leave(openID) }
        if holders[key] == nil { holders[key] = openID }
        return holders[key] == openID
    }

    mutating func wait(for key: ProjectRunKey, _ openID: UUID, _ continuation: CheckedContinuation<Void, Never>) {
        waiters.append(Waiter(key: key, openID: openID, continuation: continuation))
    }

    /// The open is over, or asks the user something. Its turn goes to the next.
    mutating func leave(_ openID: UUID) {
        var resumed = waiters.filter { $0.openID == openID }
        waiters.removeAll { $0.openID == openID }
        for key in holders.filter({ $0.value == openID }).keys {
            holders[key] = nil
            guard let next = waiters.firstIndex(where: { $0.key == key }) else { continue }
            holders[key] = waiters[next].openID
            resumed.append(waiters.remove(at: next))
        }
        for waiter in resumed { waiter.continuation.resume() }
    }
}

/// How an open of a Project on a server that keeps Projects running goes on.
enum ProjectServerRunState {
    /// Not for this open: today's way.
    case notForIt
    case ask(RemoteServerRef)
    case known(ProjectServerRun, RemoteServerRef)
}

/// The part of `requestOpenProject` behind `FeatureFlags.projectRuns` (#1023):
/// ask the server what runs, show that, or have the server start the Project.
/// Batty itself types nothing here, and ends no terminal.
extension AppStateStore {
    /// How long an open shows nothing while it waits for its server.
    static let openingSheetDelay: Duration = .seconds(1)
    /// How often an open looks again after the server said that it changed.
    static let mostServerLooks = 3

    func serverRunState(of openID: UUID, project: Project, target: ProjectOpenTarget) -> ProjectServerRunState {
        guard featureFlags.projectRuns, let open = pendingStartupOpens[openID], case .remote(let server, _, _) = target,
              project.layout.panes.contains(where: { $0.kind == .terminal && !$0.tabs.isEmpty }) else { return .notForIt }
        guard let known = open.serverRun, known.pin == server.pin else { return .ask(server) }
        return known.outcome == .noRuns ? .notForIt : .known(known, server)
    }

    /// Whether none of the Project's terminals that `session` shows still
    /// runs, as far as its Tabs know. An open then asks the server, instead of
    /// leading to a Session where nothing can be done.
    func showsNothingThatRuns(_ session: SessionRuntime, of project: Project) -> Bool {
        guard featureFlags.projectRuns, remoteTerminalsEnabled, project.opensRemotely, let pin = project.remote?.serverKeyHash,
              session.remoteHome?.server.pin == pin || session.runPlace != nil, ownServerKeyHash(for: project) == nil,
              heldRemoteLayout?.holds(sessionID: session.id) != true,
              project.layout.panes.contains(where: { $0.kind == .terminal && !$0.tabs.isEmpty }) else { return false }
        return !session.tree.allPanes.lazy.flatMap(\.tabs).contains { tab in
            guard let remote = tab.remote, remote.server.pin == pin else { return false }
            // A Tab that hasn't connected yet can't know what the server said.
            if case .live = remote.connection {} else if remote.projectEnd != nil { return false }
            return remote.connection.isConnectedOrConnecting
                && (session.run == nil || tab.runSlot != nil || tab.remoteBridge?.isRunMember == true)
        }
    }

    // MARK: - Asking

    /// Asks the server what runs of the Project, and keeps the answer in the
    /// open. The open is read again after it.
    func askServerRun(_ openID: UUID, _ server: RemoteServerRef) async {
        guard let projectID = pendingStartupOpens[openID]?.projectID else { return }
        pendingStartupOpens[openID]?.isWaitingForItsSheet = true
        showOpeningSheetSoon(openID, server: server)
        let key = ProjectRunKey(projectID: projectID, pin: server.pin)
        guard await !waitedForRunTurn(key, openID) else { return }
        await waitForRunPlaces(andArrangementOf: key)
        guard pendingStartupOpens[openID] != nil else { return }
        let opener = runOpener(projectID, on: server)
        var outcome = await serverWork(openID) { await opener.look(beforeStart: true) }
        if isStillEnding(outcome, key) { outcome = .ending }
        await keep(outcome, from: opener, server, in: openID)
    }

    /// False when `id` has the turn for `key` now. Otherwise it returns once
    /// another one gave up the turn: everything can be different then.
    func waitedForRunTurn(_ key: ProjectRunKey, _ id: UUID) async -> Bool {
        guard !projectRunTurns.take(key, for: id) else { return false }
        logger.notice("project \(key.projectID, privacy: .public) is being opened already; waiting")
        await withCheckedContinuation { projectRunTurns.wait(for: key, id, $0) }
        return true
    }

    /// An ended Tab that was just closed gives up its place first. With `key`, what a Session of
    /// that Project just left behind is written first too.
    func waitForRunPlaces(andArrangementOf key: ProjectRunKey? = nil) async {
        let (task, sender) = (runPlaceTask, featureFlags.projectRuns ? arrangementSender : nil)
        let written = key.flatMap { key in sender?.isBusy(key) == true ? key : nil }
        guard task != nil || written != nil else { return }
        _ = await RemoteServerDirectory.answer(within: Self.ownBelfryWaitLimit, clock: remoteListWaitClock) { () -> Bool? in
            await task?.value
            if let written { await sender?.settled(written) }
            return true
        }
    }

    func runOpener(_ projectID: UUID, on server: RemoteServerRef) -> ProjectRunOpener {
        let registry = remoteTerminalRegistry
        return ProjectRunOpener(projectID: projectID, server: server, calls: remoteCalls, clientName: belfryClientName, clock: projectRunClock,
                                sentStarts: projectSentStarts) {
            registry.noteCreateUnanswered(pin: $0)
        }
    }

    /// Has the server take the Project's older terminals into a run.
    func adoptOnServer(_ openID: UUID, _ run: ProjectServerRun, _ server: RemoteServerRef, project: Project) async {
        let outcome = await serverWork(openID) { await run.opener.adopt(project) }
        await keep(outcome, from: run.opener, server, in: openID)
    }

    private func keep(_ outcome: ProjectRunOutcome, from opener: ProjectRunOpener, _ server: RemoteServerRef, in openID: UUID) async {
        guard pendingStartupOpens[openID] != nil else { return }
        guard outcome != .startOver else {
            lookAgain(openID, server: server)
            return
        }
        var run = ProjectServerRun(pin: server.pin, opener: opener, outcome: outcome)
        switch outcome {
        case .running, .watchOnly: run.device = await device(on: server)
        default: break
        }
        pendingStartupOpens[openID]?.serverRun = run
    }

    func device(on server: RemoteServerRef) async -> DeviceInfo? {
        let calls = remoteCalls
        return await RemoteServerDirectory.answer(within: Self.ownBelfryWaitLimit, clock: remoteListWaitClock) { () -> DeviceInfo? in
            guard case .device(let device)? = try? await calls.call(.device(server.target)) else { return nil }
            return device
        }
    }

    /// Whether the open brings back what the server lost, and doesn't start the saved Project.
    func startsAgain(_ openID: UUID, _ run: ProjectServerRun) -> Bool {
        guard case .notRunning(isLost: true) = run.outcome, let lost = run.opener.lostRun else { return false }
        return pendingStartupOpens[openID]?.startsAsSaved != lost.id
    }

    /// After a Start Again that ended without a Session. `looksAgainOn`: the server said that there is
    /// nothing to bring back.
    func goOnOpening(_ openID: UUID, looksAgainOn server: RemoteServerRef? = nil) {
        if let server { lookAgain(openID, server: server) }
        guard pendingStartupOpens[openID] != nil else { return }
        pendingStartupOpens[openID]?.serverRun = nil
        projectOpenTask = Task { await gatherAndOpen(openID) }
    }

    /// The server started nothing, since it isn't as it was a moment ago.
    private func lookAgain(_ openID: UUID, server: RemoteServerRef) {
        guard let open = pendingStartupOpens[openID] else { return }
        pendingStartupOpens[openID]?.serverRun = nil
        pendingStartupOpens[openID]?.startSentTo = nil
        pendingStartupOpens[openID]?.serverLooks += 1
        if open.serverLooks + 1 >= Self.mostServerLooks { endOpen(openID, on: server, outcome: .startOver) }
    }

    /// Runs `work` so that `cancelProjectOpen(id:)` can cancel it.
    private func serverWork(_ openID: UUID, _ work: @escaping @MainActor () async -> ProjectRunOutcome) async -> ProjectRunOutcome {
        let task = Task { await work() }
        pendingStartupOpens[openID]?.serverWork = task
        let outcome = await task.value
        pendingStartupOpens[openID]?.serverWork = nil
        return outcome
    }

    // MARK: - Starting

    /// Why the Project can't be started on `server`, whatever the user allows.
    func problemOfStarting(_ project: Project, _ run: ProjectServerRun, on server: RemoteServerRef) -> ProjectRunProblem? {
        do throws(ProjectRunDefinition.Problem) {
            _ = try ProjectRunDefinition.make(project, pastesCommands: run.opener.pastesCommands)
            return nil
        } catch {
            return .cannotStart(error, project: project, server: server.name)
        }
    }

    /// Has the server start the Project, with its commands if `allowed` says
    /// so. Call it in the turn in which `project` was compared with what the
    /// user allowed: what is sent is made here, before anything is awaited.
    func startOnServer(
        _ openID: UUID, _ run: ProjectServerRun, _ server: RemoteServerRef, project: Project, folders: [String: FolderPresence], allowed: ProjectStartupOutcome
    ) async {
        var started = project
        if !allowed.runCommands { started.runStartupCommandsOnOpen = false }
        let definition: ProjectRunDefinition
        do throws(ProjectRunDefinition.Problem) {
            definition = try ProjectRunDefinition.make(started, pastesCommands: run.opener.pastesCommands)
        } catch {
            endOpen(openID, with: .failure(ProjectOpenError.onServer(.cannotStart(error, project: project, server: server.name))))
            return
        }
        let program = pendingStartupOpens[openID]?.program
        guard let window = projectWindow(for: program) else {
            endOpen(openID, with: .failure(ProjectOpenError.noWindow))
            return
        }
        guard countsForProgram(ProgramProjectRule.size(of: project.layout), program) else { return cancelProjectOpen(id: openID) }
        if program != nil { run.opener.isWanted = { [weak self] in self?.programMayGoOn(openID) == true } }
        let grid = window.selectedSession?.tree.focusedPane.activeTab?.terminal.surfaceSize
            .map { TerminalGrid(columns: $0.columns, rows: $0.rows) }
        store(allowed.approval, of: project.id)
        // A look allows one start, and the next step needs a new one.
        pendingStartupOpens[openID]?.serverRun = nil
        pendingStartupOpens[openID]?.startSentTo = server.name
        let sent = started
        let outcome = await serverWork(openID) { await run.opener.start(definition, of: sent, grid: grid) }
        guard pendingStartupOpens[openID] != nil else { return }
        switch outcome {
        case .running(let running):
            var known = ProjectServerRun(pin: server.pin, opener: run.opener, outcome: outcome)
            if !running.startedHere { known.device = await device(on: server) }
            let own = run.opener.sent.flatMap { sent in
                if case .project(let definition, let layout) = sent.source { ProjectRunStart(definition: definition, layout: layout) } else { nil }
            }
            show(openID, known, server, project: project, folders: folders, start: running.startedHere ? own : nil)
        case .watchOnly(let terminals, _) where !terminals.isEmpty:
            let known = ProjectServerRun(pin: server.pin, opener: run.opener, outcome: outcome, device: await device(on: server))
            show(openID, known, server, project: project, folders: folders)
        case .startOver:
            lookAgain(openID, server: server)
        case .unclear, .interrupted:
            // The next one asks about the commands, also of the lost run.
            if let lost = run.opener.lostRun { unclearLostRuns[ProjectRunKey(projectID: project.id, pin: server.pin)] = lost.id }
            endOpen(openID, on: server, outcome: outcome)
        default:
            endOpen(openID, on: server, outcome: outcome, hadEnded: run.opener.hadEnded)
        }
    }

    private func store(_ approval: ProjectStartupApproval?, of projectID: UUID) {
        guard let approval else { return }
        do {
            try projectStore.recordApproval(id: projectID, approval)
        } catch {
            logger.error("could not store the approval hash: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Showing

    /// Ends the open with what the server said: a Session on what runs, or why
    /// there is none. Starts nothing.
    func show(
        _ openID: UUID, _ run: ProjectServerRun, _ server: RemoteServerRef, project: Project, folders: [String: FolderPresence], start: ProjectRunStart? = nil
    ) {
        if endedProgramOpen(openID) { return }
        guard let open = pendingStartupOpens[openID] else { return }
        let (status, terminals, reason): (RunStatus?, [TerminalInfo], ProjectRunWatchReason?)
        var results: [GatewayRunSlotResult] = []
        switch run.outcome {
        case .running(let running):
            (status, terminals, reason) = (running.run, running.terminals, nil)
            results = running.results
            if !running.notJoined.isEmpty {
                logger.notice("\(running.notJoined.count, privacy: .public) terminals of project \(project.id, privacy: .public) didn't join its run")
            }
        case .watchOnly(let some, let why) where !some.isEmpty:
            (status, terminals, reason) = (nil, some, why)
        default:
            endOpen(openID, on: server, outcome: run.outcome, hadEnded: run.opener.hadEnded)
            return
        }
        // What the user allowed is still remembered, as for a faster open.
        if start == nil, let answer = open.answer, answer.commandsHash == project.startupCommandsHash {
            store(outcome(for: answer, of: open, project: project, target: answer.target).approval, of: project.id)
        }
        let startedHere = if case .running(let running) = run.outcome { running.startedHere } else { false }
        // Another Mac brought back what a Session here showed.
        let key = ProjectRunKey(projectID: project.id, pin: server.pin)
        if start == nil, case .running(let running) = run.outcome, open.program != nil, sessionToBringBack(by: running, key) != nil,
           !countsForProgram(running.run.slots.count, open.program) { return cancelProjectOpen(id: openID) }
        if start == nil, case .running(let running) = run.outcome, let back = sessionBroughtBack(by: running, key, on: server),
           let session = focusProjectSession(of: project, fromCli: open.fromCli, program: open.program, where: { $0 === back.session }) {
            let note = back.note ?? .limitedView(notShown: .init(), watches: Self.watches(running.run, terminals, device: run.device), reason: nil, server: server.name)
            endOpen(openID, with: .success(ProjectOpenResult(session: session, wasCreated: false, attached: !startedHere, note: note)))
            return
        }
        let result: RunAttachResult
        do {
            result = try attachSession(
                id: project.id, pin: server.pin, run: status, terminals: terminals, start: start, notStarted: ProjectRunProblem.errors(of: results), folders: folders,
                onServer: open.requestedServer, contentFactory: open.contentFactory, fromCli: open.fromCli, program: open.program)
        } catch {
            logger.error("nothing shows project \(project.id, privacy: .public), which runs: \(error.localizedDescription, privacy: .public)")
            endOpen(openID, with: .failure(open.startSentTo == nil ? error : ProjectOpenError.onServer(.notShown(server: server.name))))
            return
        }
        switch result {
        case .opened(let session, let notShown):
            let watches = Self.watches(status, terminals, device: run.device)
            var note = start.map { ProjectRunProblem.notStarted(results, of: $0.definition, server: server.name) }
                ?? .notStarted(results, names: status.map { names(of: $0, in: nil) } ?? [:], server: server.name)
            note = note ?? .limitedView(notShown: notShown, watches: watches, reason: reason, server: server.name)
            if start != nil, let change = open.changeNote { note = change.followed(by: note) }
            if open.program == nil { takeOldPlaces(by: session, alive: Self.alive(status, terminals, startedHere: startedHere), fromCli: open.fromCli) }
            endOpen(openID, with: .success(ProjectOpenResult(session: session, wasCreated: true, attached: !startedHere, note: note)))
        case .focused(let session, let withoutTab):
            if !withoutTab.isEmpty { logger.notice("\(withoutTab.count, privacy: .public) running terminals have no Tab in the open Session") }
            endOpen(openID, with: .success(ProjectOpenResult(session: session, wasCreated: false)))
        case .nothingToShow(let notShown):
            let problem: ProjectRunProblem = notShown.hiddenFromThisMac > 0
                ? .hidden(project: project.name, server: server.name) : .hasEnded(server: server.name)
            endOpen(openID, with: .failure(ProjectOpenError.onServer(problem)))
        case .opensElsewhere:
            endOpen(openID, with: .failure(ProjectOpenError.onServer(.notShown(server: server.name))))
        }
    }

    /// The Session here whose places `running` has, now showing that, with what the user should know.
    /// Nil when there is none, or when a Session shows this run already.
    func sessionBroughtBack(by running: ProjectRunning, _ key: ProjectRunKey, on server: RemoteServerRef) -> (session: SessionRuntime, note: ProjectRunProblem?)? {
        sessionToBringBack(by: running, key).map { ($0, bringBack(running, in: $0, on: server)) }
    }

    private func sessionToBringBack(by running: ProjectRunning, _ key: ProjectRunKey) -> SessionRuntime? {
        guard featureFlags.projectRuns, !windows.contains(where: { $0.sessions.contains { $0.run?.runID == running.run.id && $0.run?.pin == key.pin } }) else { return nil }
        return sessionOfEarlierRun(running.run, key)
    }

    /// The terminals that still run, when the server's answer is sure to have all that a Session here
    /// could show. Right after a start nothing older runs.
    static func alive(_ run: RunStatus?, _ terminals: [TerminalInfo], startedHere: Bool) -> Set<String>? {
        guard let run else { return nil }
        let members = run.slots.compactMap(\.terminal)
        if startedHere { return Set(members) }
        return run.slots.allSatisfy(\.visible) ? Set(members + terminals.filter(\.isLive).map(\.id)) : nil
    }

    /// Whether some running terminal is another device's, and this Mac may
    /// only watch those.
    static func watches(_ run: RunStatus?, _ terminals: [TerminalInfo], device: DeviceInfo?) -> Bool {
        guard let device, !device.permissions.contains("controlOthers") else { return false }
        let creators = run.map { $0.slots.filter { $0.visible && $0.state == .running }.map(\.creator) } ?? terminals.filter(\.isLive).map(\.creator)
        return creators.contains { creator in
            if case .device(_, let key)? = creator { key != device.keyHash } else { false }
        }
    }

    private func endOpen(_ openID: UUID, on server: RemoteServerRef, outcome: ProjectRunOutcome, hadEnded: Bool = false) {
        noteSignIn(neededBy: outcome, on: server)
        noteForProgram(outcome, openID: openID)
        let name = pendingStartupOpens[openID].flatMap { projectStore.project(id: $0.projectID)?.name } ?? ""
        let problem = ProjectRunProblem.of(outcome, project: name, server: server.name, hadEnded: hadEnded)
        endOpen(openID, with: .failure(problem.map(ProjectOpenError.onServer) ?? .cancelled))
    }

    /// The next open has the user sign in first.
    func noteSignIn(neededBy outcome: ProjectRunOutcome, on server: RemoteServerRef) {
        guard case .failed(.signInRequired(let needed)) = outcome, !needed.isTemporary else { return }
        remoteServerDirectory.noteAccount(pin: server.pin, needed.account)
    }

    /// Whether to show the user `note` about the Session that just opened. What
    /// the server lets this Mac do is the same at every open, so that is said
    /// once until Batty quits.
    func shouldShow(_ note: ProjectRunProblem, of projectID: UUID) -> Bool {
        !note.isLasting || shownProjectNotes[projectID, default: []].insert(note.title).inserted
    }

    // MARK: - The sheet while it waits

    /// Not for a `batty` call: nobody at the Mac asked for that open, and its
    /// caller has a time limit of its own. Nor for a program's.
    private func showOpeningSheetSoon(_ openID: UUID, server: RemoteServerRef) {
        guard let open = pendingStartupOpens[openID], !open.fromCli, open.program == nil, open.openingSheet == nil else { return }
        pendingStartupOpens[openID]?.openingSheet = openingSheet(openID) { [weak self] in
            self?.pendingStartupOpens[openID].flatMap { self?.projectStore.project(id: $0.projectID)?.name }.map { Self.openingTitle($0, on: server) }
        }
    }

    static func openingTitle(_ name: String, on server: RemoteServerRef) -> String {
        String(localized: "Opening \u{201C}\(name)\u{201D} on \(server.name)\u{2026}",
               comment: "A Project is opening on a server; the arguments are the Project's and the server's name")
    }

    /// Shows the sheet of `id` once its server took its time. `title` is nil
    /// when that is over by then.
    func openingSheet(_ id: UUID, title: @escaping () -> String?) -> Task<Void, Never> {
        let clock = remoteListWaitClock
        return Task {
            await clock.sleep(for: Self.openingSheetDelay)
            guard !Task.isCancelled, let title = title(), let window = defaultTargetWindow() else { return }
            window.pendingProjectOpenings.append(ProjectOpeningRequest(id: id, title: title))
        }
    }

    /// Whether the sheet was up.
    @discardableResult
    func withdrawOpeningSheet(of openID: UUID) -> Bool {
        pendingStartupOpens[openID]?.openingSheet?.cancel()
        pendingStartupOpens[openID]?.openingSheet = nil
        return removeOpeningSheet(of: openID)
    }

    @discardableResult
    func removeOpeningSheet(of openID: UUID) -> Bool {
        var wasUp = false
        for window in windows where window.pendingProjectOpenings.contains(where: { $0.id == openID }) {
            window.pendingProjectOpenings.removeAll { $0.id == openID }
            wasUp = true
        }
        return wasUp
    }

    /// The sheet's Cancel. A sheet that is no longer up is ignored.
    func cancelProjectOpening(requestID: UUID) {
        guard windows.contains(where: { $0.pendingProjectOpenings.contains { $0.id == requestID } }) else { return }
        cancelProjectAttach(id: requestID)
        cancelProjectEnd(id: requestID)
        cancelRestart(id: requestID)
        cancelStartAgain(id: requestID)
        cancelProjectOpen(id: requestID)
    }
}
