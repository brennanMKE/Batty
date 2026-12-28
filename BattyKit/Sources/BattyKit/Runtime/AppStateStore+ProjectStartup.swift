// AppStateStore+ProjectStartup.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectStartup")

public struct ProjectStartupTrustRequest: Identifiable, Sendable, Equatable {
    /// The sheet's own id. An open that asks again shows a sheet with a new
    /// one, so a second click on the first can't answer the second.
    public let id: UUID
    /// The open it belongs to, the same for all of its sheets.
    public let openID: UUID
    public let projectID: UUID
    public let projectName: String
    public let commandsHash: String
    public let rows: [ProjectStartupCommandRow]
    /// False for an Open on Server and for a separate copy: the sheet offers
    /// no "Don't ask again".
    public var canRemember: Bool = true
    /// The one-off server's name for an Open on Server, else nil.
    public var serverName: String? = nil
    /// Set when it opens on this Mac in place of its server.
    var instead: ProjectOpensHereInstead? = nil
}

/// The dialog of an open whose Project already runs in this Mac's own Belfry.
public struct ProjectRunningRequest: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let openID: UUID
    public let projectName: String

    nonisolated static func title(projectName: String) -> String {
        String(localized: "\u{201C}\(projectName)\u{201D} is already running on this Mac, in Belfry",
               comment: "Opening a Project that already runs in the Belfry server on this Mac; the argument is the Project's name")
    }
}

/// Why a Project that opens on a server opens on this Mac.
enum ProjectOpensHereInstead: Sendable, Equatable {
    case remoteOff(server: String)
    case notPaired(server: String)
    /// This Mac is paired with a server of that name, but the Project names
    /// another key.
    case newKey(server: String)
    /// This Mac is the server; only the folder is another.
    case otherFolder

    /// Nil when the folder in the rows says it all.
    var explanation: String? {
        switch self {
        case .remoteOff(let server):
            String(localized: "Opens on this Mac instead of \(VisibleFolder.text(server)), because Remote Terminals is off.",
                   comment: "Startup command question; the argument is a server's name")
        case .notPaired(let server):
            String(localized: "Opens on this Mac instead of \(VisibleFolder.text(server)), because this Mac isn\u{2019}t paired with \(VisibleFolder.text(server)).",
                   comment: "Startup command question; both arguments are the same server's name")
        case .newKey(let server):
            String(localized: "Opens on this Mac instead of \(VisibleFolder.text(server)), because \(VisibleFolder.text(server)) has a new key.",
                   comment: "Startup command question; both arguments are the same server's name. The key identifies a paired server")
        case .otherFolder:
            nil
        }
    }
}

/// An open from its request to its end, through every question.
struct PendingStartupOpen {
    /// What a trust sheet says.
    struct Question {
        var sheetID: UUID
        var commandsHash: String
        var target: ProjectOpenTarget
    }

    /// The user's choice, and the commands and the place it was made for.
    struct Answer {
        var choice: ProjectStartupChoice
        var commandsHash: String
        var target: ProjectOpenTarget
    }

    /// What is known of the Project in this Mac's own Belfry.
    enum OwnBelfry: Equatable {
        /// It doesn't run there, or Belfry didn't say.
        case notRunning
        case running(terminals: Int)
        /// It runs there, and the user wants another copy here all the same.
        case separateCopy
    }

    var projectID: UUID
    var mode: AppStateStore.ProjectOpenMode
    /// The server as requested, before `remoteOverride` normalizes it, so
    /// every step keeps the focus rule for the requested server.
    var requestedServer: ProjectRemote?
    var fromCli: Bool
    /// Set when a program in a remote terminal asked for it (`project.open`).
    var program: ProgramOpenOrigin?
    var contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)?
    var completion: ((Result<AppStateStore.ProjectOpenResult, Error>) -> Void)?
    /// The sheet that is up now.
    var question: Question?
    var answer: Answer?
    /// The answer of the Belfry with this key; one from another key says nothing.
    var ownBelfry: (serverKeyHash: String, state: OwnBelfry)?
    /// The server was asked, and the user signed in if it needs that. Once for
    /// each open: a page that gives no recent sign-in doesn't come back.
    var isPastSignIn = false
    /// A sheet waits to know where the Project opens, or the open waits to
    /// know, or to hear from the user, about a Project that already runs here,
    /// or for the sign-in.
    var isWaitingForItsSheet = false
    /// Set once nobody waits for another answer: called in place of showing a
    /// sheet, and the open then ends.
    var endsInsteadOfAsking: (() -> Void)?
    /// What the Project's server said (`FeatureFlags.projectRuns`). Asked again
    /// after every question to the user.
    var serverRun: ProjectServerRun?
    /// The question or the start that the open waits for now.
    var serverWork: Task<ProjectRunOutcome, Never>?
    var serverLooks = 0
    /// The server that was told to start the Project, by name.
    var startSentTo: String? {
        didSet { program?.wasSent = startSentTo != nil }
    }
    /// The lost run in whose place the user, or a `batty` call, wants the saved Project.
    var startsAsSaved: String?
    /// Told to a `batty` call once the Project started for `startsAsSaved`.
    var changeNote: ProjectRunProblem?
    /// Shows the sheet with Cancel once the server takes its time.
    var openingSheet: Task<Void, Never>?

    /// Its sheet is up, and its server said that nothing of the Project runs.
    var asksAboutStarting: Bool { question != nil && serverRun != nil }

    func isSeparateCopy(of project: Project) -> Bool {
        guard let ownBelfry, ownBelfry.serverKeyHash == project.remote?.serverKeyHash else { return false }
        return ownBelfry.state == .separateCopy
    }
}

/// What an open does next.
private enum ProjectOpenStep {
    /// Nothing: it has ended, or its sheet is up.
    case none
    /// Its sheet needs this folder's answer first.
    case askFolder(String, for: Project)
    /// This Mac is the Project's server: does it already run in its Belfry?
    case askOwnBelfry(serverKeyHash: String)
    /// Its sheet needs the paired servers first.
    case awaitServers(for: Project)
    /// It opens on this server, which may need a recent sign-in.
    case signInFirst(RemoteServerRef)
    /// It opens on this server, which may keep it running.
    case askServerRun(RemoteServerRef)
    /// Terminals of an older Batty run there: into a run with them.
    case adoptOnServer(ProjectServerRun, RemoteServerRef, Project)
    /// It ran there until the server restarted: all of it comes back (`startAgain`).
    case startAgainOnServer(RemoteServerRef, Project)
    /// Nothing of it runs there, and the user allowed what this says.
    case startOnServer(ProjectServerRun, RemoteServerRef, Project, ProjectStartupOutcome)
    /// No question before all the folders of the Project have answered.
    case open(Project)
}

extension AppStateStore {
    /// Opens a Project the way a user-facing entry point does: applies the
    /// startup-command policy (`ProjectStartupTrust`), asking first when the
    /// command set is new or has changed, or when the Project opens somewhere
    /// it isn't approved for. `completion` runs once, when the
    /// Session exists or the open failed; if the user answers the sheet it
    /// runs after that answer, and with `ProjectOpenError.cancelled` if they
    /// dismiss it. Focusing a Project that is already open never prompts and
    /// never runs commands. A Project that opens on this Mac and names no
    /// folder here fails with `ProjectOpenError.noLocalFolder` before anything
    /// is asked: the folder is part of what an approval covers. A Project that
    /// opens here because this Mac is its server, and already runs in this
    /// Mac's Belfry, opens only as a separate copy that the user asked for; a
    /// `batty` call asks for it with `.openNew`, and fails otherwise.
    ///
    /// A Project that the user opens in the app on a server bound to an account
    /// has them sign in first, when their sign-in there isn't recent; if they
    /// cancel, nothing opens. A `batty` call never shows that page.
    ///
    /// Call from an event handler (menu, palette, sheet button, XPC
    /// request), never from `body`/`onAppear`: it appends to
    /// `WindowRuntime.pendingStartupTrusts` or `pendingRunningProjects`, which
    /// present the sheet and the dialog.
    ///
    /// Returns the id of the open, which it keeps through every question
    /// (pass it to `cancelProjectOpen(id:)` to end it), or nil when it has
    /// already ended. `fromCli` marks the watch events as driven by a
    /// `batty` call. `onServer` opens on that server this one time; the
    /// commands are checked against the Project as it opens there, and that
    /// approval is never remembered. `withoutRunning` opens it without its
    /// startup commands and asks nothing about them.
    ///
    /// On a server that keeps Projects running (`FeatureFlags.projectRuns`),
    /// the server is asked first. What runs is shown. What ran until the server
    /// restarted starts again, with every Tab that it had (`startAgain`), and
    /// otherwise the server starts the saved Project, once the commands are
    /// allowed.
    @discardableResult
    public func requestOpenProject(
        id projectID: UUID,
        mode: ProjectOpenMode = .focusExistingOrOpen,
        onServer requested: ProjectRemote? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        fromCli: Bool = false,
        withoutRunning: Bool = false,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)? = nil
    ) -> UUID? {
        requestOpenProject(
            id: projectID, mode: mode, onServer: requested, contentFactory: contentFactory, fromCli: fromCli,
            withoutRunning: withoutRunning, program: nil, completion: completion)
    }

    /// `program` is the one in a remote terminal that asked for the open
    /// (`ProgramOpenOrigin`). Without one it is the user's own.
    @discardableResult
    func requestOpenProject(
        id projectID: UUID,
        mode: ProjectOpenMode = .focusExistingOrOpen,
        onServer requested: ProjectRemote? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        fromCli: Bool = false,
        withoutRunning: Bool = false,
        program: ProgramOpenOrigin?,
        completion: ((Result<ProjectOpenResult, Error>) -> Void)? = nil
    ) -> UUID? {
        let openID = UUID()
        pendingStartupOpens[openID] = PendingStartupOpen(
            projectID: projectID, mode: mode, requestedServer: requested, fromCli: fromCli, program: program,
            contentFactory: contentFactory, completion: completion)
        beginProgramOpen(program, as: openID)
        if withoutRunning {
            pendingStartupOpens[openID]?.answer = PendingStartupOpen.Answer(choice: .openWithoutRunning, commandsHash: "", target: .thisMac(root: ""))
        }
        let step = nextStep(of: openID)
        switch step {
        case .askFolder, .askOwnBelfry, .signInFirst, .askServerRun:
            if let waiting = joinWaitingOpen(openID) { return waiting }
        default: break
        }
        carryOn(openID, from: step)
        return pendingStartupOpens[openID] == nil ? nil : openID
    }

    /// Ends an open wherever it is: its sheet goes away, and nothing opens. A
    /// start that was sent to a server can't be taken back, and the open fails
    /// with that.
    public func cancelProjectOpen(id openID: UUID) {
        guard let open = pendingStartupOpens[openID] else { return }
        // It ends the open, and says what may have been sent.
        guard pendingStartsAgain[openID] == nil else { return cancelStartAgain(id: openID) }
        open.serverWork?.cancel()
        endOpen(openID, with: .failure(open.startSentTo.map { ProjectOpenError.onServer(.mayStillStart(server: $0)) } ?? .cancelled))
    }

    /// The server that was told to start the Project of this open, and hasn't
    /// answered.
    func serverStarting(openID: UUID) -> String? {
        pendingStartupOpens[openID]?.startSentTo ?? pendingStartsAgain[openID].flatMap { $0.isSent ? $0.server.name : nil }
    }

    /// Whether the open waits for the user's answer to its trust sheet, or to
    /// the question before its Project starts again.
    func isAskingAboutStartupCommands(openID: UUID) -> Bool {
        pendingStartupOpens[openID]?.question != nil || isAskingAboutStartAgain(openID)
    }

    /// For a caller whose time is up. An open that the user has answered goes on,
    /// but asks nothing more: if it would have to, it calls `wouldAsk` and
    /// ends. False, changing nothing, for an open without an answer.
    func finishAnsweredOpen(id openID: UUID, wouldAsk: @escaping () -> Void) -> Bool {
        guard let open = pendingStartupOpens[openID], open.question == nil,
              open.answer != nil || (pendingStartsAgain[openID]?.isAnswered == true && !isAskingAboutStartAgain(openID)) else { return false }
        pendingStartupOpens[openID]?.endsInsteadOfAsking = wouldAsk
        return true
    }

    /// The trust sheet's buttons. A sheet that is no longer up (a
    /// double click, a closed window) is ignored.
    public func resolveStartupTrust(requestID: UUID, choice: ProjectStartupChoice) {
        guard let openID = openID(ofSheet: requestID), let question = pendingStartupOpens[openID]?.question else { return }
        withdrawSheet(of: openID)
        pendingStartupOpens[openID]?.answer = PendingStartupOpen.Answer(
            choice: choice, commandsHash: question.commandsHash, target: question.target)
        // The sheet may have been up for long; another Mac may have started it.
        if pendingStartupOpens[openID]?.ownBelfry?.state == .notRunning { pendingStartupOpens[openID]?.ownBelfry = nil }
        pendingStartupOpens[openID]?.serverRun = nil
        carryOn(openID, from: nextStep(of: openID))
    }

    /// The trust sheet was dismissed without a choice: nothing opens.
    public func cancelStartupTrust(requestID: UUID) {
        guard let openID = openID(ofSheet: requestID) else { return }
        cancelProjectOpen(id: openID)
    }

    /// The buttons of the dialog about a Project that already runs in this
    /// Mac's Belfry. A dialog that is no longer up is ignored.
    public func resolveRunningProject(requestID: UUID, openSeparateCopy: Bool) {
        guard let openID = windows.lazy.flatMap(\.pendingRunningProjects).first(where: { $0.id == requestID })?.openID else { return }
        guard openSeparateCopy else {
            cancelProjectOpen(id: openID)
            return
        }
        withdrawRunningQuestion(of: openID)
        openSeparately(openID)
        // In a task, so that the trust sheet comes after the dialog is gone.
        projectOpenTask = Task { await gatherAndOpen(openID) }
    }

    /// Commands that were allowed before it was known that the Project already
    /// runs have to be allowed again.
    private func openSeparately(_ openID: UUID) {
        pendingStartupOpens[openID]?.ownBelfry?.state = .separateCopy
        if case .run? = pendingStartupOpens[openID]?.answer?.choice { pendingStartupOpens[openID]?.answer = nil }
    }

    private func withdrawRunningQuestion(of openID: UUID) {
        for window in windows where window.pendingRunningProjects.contains(where: { $0.openID == openID }) {
            window.pendingRunningProjects.removeAll { $0.openID == openID }
        }
    }

    private func openID(ofSheet sheetID: UUID) -> UUID? {
        pendingStartupOpens.first { $0.value.question?.sheetID == sheetID }?.key
    }

    private func withdrawSheet(of openID: UUID) {
        guard let sheetID = pendingStartupOpens[openID]?.question?.sheetID else { return }
        pendingStartupOpens[openID]?.question = nil
        for window in windows where window.pendingStartupTrusts.contains(where: { $0.id == sheetID }) {
            window.pendingStartupTrusts.removeAll { $0.id == sheetID }
        }
    }

    func endOpen(_ openID: UUID, with result: Result<ProjectOpenResult, Error>) {
        withdrawSheet(of: openID)
        withdrawRunningQuestion(of: openID)
        withdrawOpeningSheet(of: openID)
        let open = pendingStartupOpens.removeValue(forKey: openID)
        projectRunTurns.leave(openID)
        open?.completion?(result)
    }

    /// Adds a repeated open, such as a second click, to the same one that is
    /// still waiting for its sheet or dialog, and returns its id. An open from the CLI
    /// neither joins nor is joined: its caller ends its own. Nor does a program's: the user's own asks, and it doesn't.
    private func joinWaitingOpen(_ openID: UUID) -> UUID? {
        guard let open = pendingStartupOpens[openID], !open.fromCli, open.program == nil else { return nil }
        guard let (id, waiting) = pendingStartupOpens.first(where: { id, other in
            id != openID && (other.isWaitingForItsSheet || other.asksAboutStarting) && !other.fromCli && other.program == nil && other.projectID == open.projectID
                && other.mode == open.mode && other.requestedServer == open.requestedServer
        }) else { return nil }
        // It may have asked the server already. Nobody else would take its sheet
        // away, or give its turn to the open that it joins.
        withdrawOpeningSheet(of: openID)
        pendingStartupOpens[openID] = nil
        projectRunTurns.leave(openID)
        // Its dialog may be up in another window, or in a minimized one.
        if let window = windows.first(where: { $0.pendingRunningProjects.contains { $0.openID == id } }) ?? windowAsking(id) { activateWindow(window) }
        if let completion = open.completion {
            pendingStartupOpens[id]?.completion = { result in
                waiting.completion?(result)
                completion(result)
            }
        }
        return id
    }

    private func focusesOpenSession(of project: Project, for open: PendingStartupOpen) -> Bool {
        open.mode == .focusExistingOrOpen && windows.contains { window in
            window.sessions.contains { session in
                Self.isFocusable(session, projectID: project.id, onServerPin: open.requestedServer?.serverKeyHash)
                    && (open.serverRun?.outcome == .noRuns || !showsNothingThatRuns(session, of: project))
            }
        }
    }

    /// The part of an open that can be decided with what is known: it focuses
    /// an open Session, fails, shows the trust sheet, or says what is missing.
    /// The sheet comes as soon as it is certain and names the right computer,
    /// before the other folders are asked for. `folders` holds the answers so
    /// far; `waitedForServers` is true when the wait for the list is over.
    private func nextStep(
        of openID: UUID, folders: [String: FolderPresence] = [:], waitedForServers: Bool = false
    ) -> ProjectOpenStep {
        if endedProgramOpen(openID) { return .none }
        guard var open = pendingStartupOpens[openID] else { return .none }
        guard let project = projectStore.project(id: open.projectID) else {
            logger.notice("requestOpenProject: unknown project id=\(open.projectID, privacy: .public)")
            endOpen(openID, with: .failure(ProjectOpenError.unknownProject(open.projectID)))
            return .none
        }
        let effective = Self.remoteOverride(open.requestedServer, for: project).map(project.opening(on:)) ?? project
        if focusesOpenSession(of: effective, for: open) {
            // Another open was faster. What the user allowed is still remembered.
            let approval = open.answer.flatMap { answer in
                answer.commandsHash == effective.startupCommandsHash
                    ? outcome(for: answer, of: open, project: effective, target: answer.target).approval : nil
            }
            complete(openID, project: effective, folders: [:], outcome: ProjectStartupOutcome(runCommands: false, approval: approval))
            return .none
        }
        // Neither depends on any folder's answer when the place is known.
        let placeWithoutFolders: Result<ProjectOpenTarget, ProjectOpenError> = Result { () throws(ProjectOpenError) in
            try projectOpenTarget(for: effective, presence: { _ in .missing })
        }
        if case .failure(.noLocalFolder(let name)) = placeWithoutFolders {
            endOpen(openID, with: .failure(ProjectOpenError.noLocalFolder(name)))
            return .none
        }
        if let key = ownServerKeyHash(for: effective) {
            guard let known = open.ownBelfry, known.serverKeyHash == key else { return .askOwnBelfry(serverKeyHash: key) }
            if case .running(let terminals) = known.state {
                guard open.fromCli else {
                    askAboutRunning(openID, project: effective)
                    return .none
                }
                guard open.mode == .openNew else {
                    endOpen(openID, with: .failure(ProjectOpenError.runningInBelfry(project.name, terminals: terminals)))
                    return .none
                }
                openSeparately(openID)
                guard let separate = pendingStartupOpens[openID] else { return .none }
                open = separate
            }
        }
        let isSeparateCopy = open.isSeparateCopy(of: effective)
        var answer = open.answer
        if let given = answer, case .run = given.choice,
           effective.startupCommandsHash != given.commandsHash || !effective.runStartupCommandsOnOpen {
            logger.notice("requestOpenProject: the commands or the run toggle changed after the answer; starting over")
            answer = nil
            pendingStartupOpens[openID]?.answer = nil
        }
        guard answer == nil, ProjectStartupTrust.decide(effective) != .skip else { return .open(effective) }

        guard let deciding = folderDecidingWhereItOpens(effective) else {
            switch placeWithoutFolders {
            case .failure(let error):
                endOpen(openID, with: .failure(error))
                return .none
            case .success(let target):
                guard ProjectStartupTrust.decide(effective, place: startupPlace(of: effective, at: target), ignoringApproval: isSeparateCopy) == .prompt else { return .open(effective) }
                if let server = serverToSignIn(to: openID, project: effective, target: target) { return .signInFirst(server) }
                if let step = stepBeforeAsking(openID, project: effective, target: target) { return step }
                ask(openID, about: effective, target: target)
                return .none
            }
        }
        // Certain wherever it opens. An approval for here may count, which only
        // the place can tell.
        guard ProjectStartupTrust.decide(effective) == .prompt, effective.approvedHereHash == nil else { return .open(effective) }
        guard defaultTargetWindow() != nil else {
            logger.error("requestOpenProject: no window available for the trust sheet")
            endOpen(openID, with: .failure(ProjectOpenError.noWindow))
            return .none
        }
        guard folders[deciding] != nil else { return .askFolder(deciding, for: effective) }
        let presence = { (path: String) in folders[path] ?? .missing }
        if !waitedForServers, projectNeedsServerList(effective, presence: presence) { return .awaitServers(for: effective) }
        do {
            let target = try projectOpenTarget(for: effective, presence: presence)
            if let server = serverToSignIn(to: openID, project: effective, target: target) { return .signInFirst(server) }
            if let step = stepBeforeAsking(openID, project: effective, target: target) { return step }
            ask(openID, about: effective, target: target)
        } catch {
            endOpen(openID, with: .failure(error))
        }
        return .none
    }

    /// What comes before the question about commands on the Project's server:
    /// only a start runs them, and only what can be started is worth asking.
    /// Nil when the question is next.
    private func stepBeforeAsking(_ openID: UUID, project: Project, target: ProjectOpenTarget) -> ProjectOpenStep? {
        switch serverRunState(of: openID, project: project, target: target) {
        case .notForIt:
            return nil
        case .ask(let server):
            return .askServerRun(server)
        case .known(let run, let server):
            guard case .notRunning = run.outcome, !startsAgain(openID, run) else { return .open(project) }
            guard let problem = problemOfStarting(project, run, on: server) else { return nil }
            endOpen(openID, with: .failure(ProjectOpenError.onServer(problem)))
            return ProjectOpenStep.none
        }
    }

    /// The server to ask for a sign-in before the Project opens there, or nil
    /// when that isn't needed or was done. Only for the user's own open, and
    /// only when it starts terminals.
    private func serverToSignIn(to openID: UUID, project: Project, target: ProjectOpenTarget) -> RemoteServerRef? {
        guard let open = pendingStartupOpens[openID], !open.fromCli, !open.isPastSignIn, case .remote(let server, _, _) = target,
              project.layout.panes.contains(where: { $0.kind == .terminal }), remoteSignInNeeded(pin: server.pin) != nil else { return nil }
        return server
    }

    /// Has the user sign in to `server`, unless it says that it isn't bound to
    /// an account any more, or says nothing: then the page would be for
    /// nothing. False when the open is over. It decides nothing else: what the
    /// open knew before may be out of date after it.
    private func signInFirst(_ openID: UUID, to server: RemoteServerRef) async -> Bool {
        if endedInsteadOfAsking(.signIn, openID) { return false }
        pendingStartupOpens[openID]?.isWaitingForItsSheet = true
        // The page may be up for long, and the server is asked again after it.
        withdrawOpeningSheet(of: openID)
        projectRunTurns.leave(openID)
        logger.notice("requestOpenProject: \(server.logLabel, privacy: .public) needs a recent sign-in; asking it first")
        guard await signInIfAsked(on: server, stillWanted: { pendingStartupOpens[openID] != nil }) else {
            endOpen(openID, with: .failure(ProjectOpenError.cancelled))
            return false
        }
        pendingStartupOpens[openID]?.isPastSignIn = true
        pendingStartupOpens[openID]?.serverRun = nil
        // The page may have been up for long; another Mac may have started it.
        if pendingStartupOpens[openID]?.ownBelfry?.state == .notRunning { pendingStartupOpens[openID]?.ownBelfry = nil }
        return pendingStartupOpens[openID] != nil
    }

    /// False when the user didn't sign in, or it isn't wanted any more. A server
    /// that says nothing gets no page.
    func signInIfAsked(on server: RemoteServerRef, stillWanted: () -> Bool) async -> Bool {
        let calls = remoteCalls
        let info = await RemoteServerDirectory.answer(within: Self.serverListWaitLimit, clock: remoteListWaitClock) { () -> ServerInfo? in
            guard case .info(let info)? = try? await calls.call(.info(server.target)) else { return nil }
            return info
        }
        guard stillWanted() else { return false }
        guard let info else { return true }
        remoteServerDirectory.noteAccount(pin: server.pin, info.account)
        return await ensureRecentSignIn(server: server)
    }

    private func askAboutRunning(_ openID: UUID, project: Project) {
        if endedInsteadOfAsking(.start, openID) { return }
        guard let window = defaultTargetWindow() else {
            logger.error("requestOpenProject: no window available for the running Project's dialog")
            endOpen(openID, with: .failure(ProjectOpenError.noWindow))
            return
        }
        window.pendingRunningProjects.append(ProjectRunningRequest(id: UUID(), openID: openID, projectName: project.name))
        if auxiliaryWindowIsKey { activateWindow(window) }
    }

    private func startupPlace(of project: Project, at target: ProjectOpenTarget) -> ProjectStartupPlace {
        target.startupPlace(of: project, home: NSHomeDirectory(), ownServerKeyHashes: remoteServerDirectory.ownServerKeyHashes)
    }

    /// Shows the trust sheet of an open. `project` is the Project as it
    /// opens, with its one-time server if it has one.
    private func ask(_ openID: UUID, about project: Project, target: ProjectOpenTarget) {
        if endedInsteadOfAsking(.approval, openID) { return }
        guard let open = pendingStartupOpens[openID] else { return }
        if let wouldAsk = open.endsInsteadOfAsking {
            wouldAsk()
            cancelProjectOpen(id: openID)
            return
        }
        guard let window = defaultTargetWindow() else {
            logger.error("requestOpenProject: no window available for the trust sheet")
            endOpen(openID, with: .failure(ProjectOpenError.noWindow))
            return
        }
        let sheetID = UUID()
        pendingStartupOpens[openID]?.question = PendingStartupOpen.Question(
            sheetID: sheetID, commandsHash: project.startupCommandsHash, target: target)
        pendingStartupOpens[openID]?.answer = nil
        pendingStartupOpens[openID]?.isWaitingForItsSheet = false
        // Others may go on meanwhile: the server is asked again after the answer.
        let replacesSheet = withdrawOpeningSheet(of: openID)
        projectRunTurns.leave(openID)
        let onServer = projectStore.project(id: project.id).flatMap { Self.remoteOverride(open.requestedServer, for: $0) }
        let request = ProjectStartupTrustRequest(
            id: sheetID,
            openID: openID,
            projectID: project.id,
            projectName: project.name,
            commandsHash: project.startupCommandsHash,
            rows: ProjectStartupTrust.rows(for: project, target: target),
            canRemember: onServer == nil && !open.isSeparateCopy(of: project),
            serverName: onServer?.serverName,
            instead: opensHereInstead(project, at: target)
        )
        guard replacesSheet else { return show(request, of: open, in: window) }
        // A window shows one sheet: this one comes once the other is gone.
        Task {
            guard pendingStartupOpens[openID]?.question?.sheetID == sheetID else { return }
            guard windows.contains(where: { $0 === window }) else { return cancelProjectOpen(id: openID) }
            show(request, of: open, in: window)
        }
    }

    private func show(_ request: ProjectStartupTrustRequest, of open: PendingStartupOpen, in window: WindowRuntime) {
        window.pendingStartupTrusts.append(request)
        // The CLI caller is waiting on this sheet, which is invisible if
        // Batty is behind another app or minimized. The same holds for a
        // GUI request made while Settings, Help or the Project Editor is
        // key: `window` is the content window behind it.
        if open.fromCli || auxiliaryWindowIsKey { activateWindow(window) }
    }

    private func opensHereInstead(_ project: Project, at target: ProjectOpenTarget) -> ProjectOpensHereInstead? {
        guard case .here = startupPlace(of: project, at: target), let remote = project.remote else { return nil }
        if remoteServerDirectory.ownServerKeyHashes.contains(remote.serverKeyHash) { return .otherFolder }
        guard featureFlags.remoteTerminals, remoteTerminalsEnabled else { return .remoteOff(server: remote.serverName) }
        let isPairedByName = remoteServerDirectory.servers.contains { server in
            ([server.name] + (remoteServerDirectory.hostnames[server.pin] ?? [])).contains {
                $0.caseInsensitiveCompare(remote.serverName) == .orderedSame
            }
        }
        return isPairedByName ? .newKey(server: remote.serverName) : .notPaired(server: remote.serverName)
    }

    /// How long an open waits for the paired servers.
    static let serverListWaitLimit: Duration = .seconds(3)
    /// How long an open waits for this Mac's own Belfry to say whether the
    /// Project runs there. It opens without the answer then.
    static let ownBelfryWaitLimit: Duration = .seconds(2)

    /// Asks for what the open needs, and goes on with the answers until it has
    /// ended or its sheet is up. The paired servers are asked for at the same
    /// time as the folders, when they haven't loaded and could still say that
    /// this Project belongs on this Mac. Each wait is limited: a folder the
    /// Project can't do without then fails the open, and servers that don't
    /// come open it on its server.
    private func carryOn(_ openID: UUID, from step: ProjectOpenStep) {
        if case .none = step { return }
        switch step {
        case .askFolder, .askOwnBelfry, .signInFirst, .askServerRun: pendingStartupOpens[openID]?.isWaitingForItsSheet = true
        default: break
        }
        projectOpenTask = Task { await gatherAndOpen(openID) }
    }

    /// Each turn of the loop reads the open and the Project again, so nothing
    /// is decided with what was true before an `await`.
    func gatherAndOpen(_ openID: UUID) async {
        var folders: [String: FolderPresence] = [:]
        var serverList: Task<Void, Never>?
        var waitedForServers = false
        defer { serverList?.cancel() }
        await askForOwnServerKeys(openID)
        while true {
            let step = nextStep(of: openID, folders: folders, waitedForServers: waitedForServers)
            switch step {
            case .none:
                return
            case .askFolder(let folder, let project):
                if serverList == nil { serverList = askForServers(deciding: project) }
                folders[folder] = await localFolders.presence(of: folder, atMost: ProjectOpenTarget.neededFolderWait)
                continue
            case .askOwnBelfry(let key):
                guard let projectID = pendingStartupOpens[openID]?.projectID else { return }
                pendingStartupOpens[openID]?.isWaitingForItsSheet = true
                let terminals = await remoteServerDirectory.runningTerminals(
                    ofProject: projectID, serverKeyHash: key, atMost: Self.ownBelfryWaitLimit, clock: remoteListWaitClock) ?? 0
                pendingStartupOpens[openID]?.ownBelfry = (key, terminals > 0 ? .running(terminals: terminals) : .notRunning)
                continue
            case .awaitServers(let project):
                if serverList == nil { serverList = askForServers(deciding: project) }
            case .signInFirst(let server):
                // From the start again after it: anything may have changed.
                if joinWaitingOpen(openID) == nil, await signInFirst(openID, to: server) { await gatherAndOpen(openID) }
                return
            case .askServerRun(let server):
                if pendingStartupOpens[openID]?.answer == nil, joinWaitingOpen(openID) != nil { return }
                await askServerRun(openID, server)
                continue
            case .adoptOnServer, .startAgainOnServer, .startOnServer:
                // Only `openOrAsk` says so.
                return
            case .open(let project):
                if serverList == nil { serverList = askForServers(deciding: project) }
                // More than once only when the Project or the servers changed.
                let unasked = projectFolders(for: project).filter { folders[$0.key] == nil }
                if !unasked.isEmpty {
                    let answers = await localFolders.presence(of: unasked)
                    folders.merge(answers) { $1 }
                    continue
                }
                if waitedForServers || !projectNeedsServerList(project, presence: { folders[$0] ?? .noAnswer }) {
                    serverList?.cancel()
                    switch openOrAsk(openID, project: project, folders: folders) {
                    case .signInFirst(let server):
                        if joinWaitingOpen(openID) == nil, await signInFirst(openID, to: server) { await gatherAndOpen(openID) }
                        return
                    case .askServerRun(let server):
                        if pendingStartupOpens[openID]?.answer == nil, joinWaitingOpen(openID) != nil { return }
                        await askServerRun(openID, server)
                        continue
                    case .adoptOnServer(let run, let server, let project):
                        await adoptOnServer(openID, run, server, project: project)
                        continue
                    case .startAgainOnServer(let server, let project):
                        // It goes on by `goOnOpening`, or ends the open.
                        await startAgain(openID, on: server, project: project, folders: folders)
                        return
                    case .startOnServer(let run, let server, let project, let allowed):
                        await startOnServer(openID, run, server, project: project, folders: folders, allowed: allowed)
                        continue
                    case .none, .askFolder, .askOwnBelfry, .awaitServers, .open:
                        return
                    }
                }
            }
            await serverList?.value
            waitedForServers = true
            let hasLoaded = remoteServerDirectory.hasLoaded
            logger.notice("requestOpenProject: paired servers loaded=\(hasLoaded, privacy: .public)")
        }
    }

    /// This Mac may be the Project's server though its Belfry wasn't up when it
    /// was last asked, as when both start at login. Without its key the Project
    /// would open here as one of a server that this Mac doesn't know, and
    /// nobody would look whether it already runs.
    private func askForOwnServerKeys(_ openID: UUID) async {
        guard let open = pendingStartupOpens[openID], let project = projectStore.project(id: open.projectID) else { return }
        let effective = Self.remoteOverride(open.requestedServer, for: project).map(project.opening(on:)) ?? project
        guard effective.opensRemotely, let key = effective.remote?.serverKeyHash,
              remoteServerDirectory.localServerKeyHashes.isEmpty, remoteServerDirectory.ownServerKeyHashes.contains(key) else { return }
        await remoteServerDirectory.refreshLocalServerKeys(atMost: Self.ownBelfryWaitLimit, clock: remoteListWaitClock)
    }

    /// Starts the limited wait for the paired servers, if they could decide
    /// where `project` opens, whichever folders are there: those are only
    /// being asked for.
    private func askForServers(deciding project: Project) -> Task<Void, Never>? {
        guard projectNeedsServerList(project, presence: { _ in .folder }) else { return nil }
        logger.notice("requestOpenProject: asking for the paired servers before opening project=\(project.id, privacy: .public)")
        let directory = remoteServerDirectory
        let clock = remoteListWaitClock
        return Task { await directory.waitUntilLoaded(atMost: Self.serverListWaitLimit, clock: clock) }
    }

    /// The last look at the place, in the same turn as the Session is made: the
    /// commands run only where they were allowed, by an answer or by a stored
    /// approval. Anywhere else the open asks, and stores and opens nothing.
    /// Nor does it when it returns a step: a sign-in, or something that the
    /// Project's server does. For a server that keeps Projects running, a
    /// start is all that needs an approval.
    private func openOrAsk(_ openID: UUID, project: Project, folders: [String: FolderPresence]) -> ProjectOpenStep {
        guard let open = pendingStartupOpens[openID] else { return .none }
        let target: ProjectOpenTarget
        do {
            target = try projectOpenTarget(for: project, presence: { folders[$0] ?? .noAnswer })
        } catch {
            endOpen(openID, with: .failure(error))
            return .none
        }
        if let server = serverToSignIn(to: openID, project: project, target: target) { return .signInFirst(server) }
        var startsOn: (run: ProjectServerRun, server: RemoteServerRef)?
        switch serverRunState(of: openID, project: project, target: target) {
        case .notForIt:
            break
        case .ask(let server):
            return .askServerRun(server)
        case .known(let run, let server):
            switch run.outcome {
            case .notRunning where startsAgain(openID, run):
                return .startAgainOnServer(server, project)
            case .notRunning:
                startsOn = (run, server)
            case .older:
                return .adoptOnServer(run, server, project)
            default:
                show(openID, run, server, project: project, folders: folders)
                return .none
            }
        }
        func go(_ outcome: ProjectStartupOutcome) -> ProjectOpenStep {
            if let startsOn { return .startOnServer(startsOn.run, startsOn.server, project, outcome) }
            complete(openID, project: project, folders: folders, outcome: outcome)
            return .none
        }
        let place = startupPlace(of: project, at: target)
        if let answer = open.answer, answer.choice == .openWithoutRunning || target.isSamePlace(as: answer.target) {
            return go(outcome(for: answer, of: open, project: project, target: target))
        }
        switch ProjectStartupTrust.decide(project, place: place, ignoringApproval: open.isSeparateCopy(of: project)) {
        case .skip:
            return go(ProjectStartupOutcome(runCommands: false, approval: nil))
        case .runWithoutPrompt:
            return go(ProjectStartupOutcome(runCommands: true, approval: nil))
        case .prompt:
            logger.notice("requestOpenProject: the commands aren't approved for where the Project opens now; asking")
            if let startsOn, let problem = problemOfStarting(project, startsOn.run, on: startsOn.server) {
                endOpen(openID, with: .failure(ProjectOpenError.onServer(problem)))
                return .none
            }
            ask(openID, about: project, target: target)
            return .none
        }
    }

    func outcome(
        for answer: PendingStartupOpen.Answer, of open: PendingStartupOpen, project: Project, target: ProjectOpenTarget
    ) -> ProjectStartupOutcome {
        let isOneTime = projectStore.project(id: project.id).flatMap { Self.remoteOverride(open.requestedServer, for: $0) } != nil
        return ProjectStartupTrust.outcome(
            for: answer.choice, project: project, place: startupPlace(of: project, at: target),
            canRemember: !isOneTime && !open.isSeparateCopy(of: project))
    }

    /// `project` is the Project as it opens, with its one-time server.
    private func complete(_ openID: UUID, project: Project, folders: [String: FolderPresence], outcome: ProjectStartupOutcome) {
        guard let open = pendingStartupOpens[openID] else { return }
        let result = Result<ProjectOpenResult, Error> {
            try openProject(
                id: project.id, folders: folders, mode: open.mode, onServer: open.requestedServer,
                contentFactory: open.contentFactory, fromCli: open.fromCli, program: open.program)
        }
        if case .success(let opened) = result, opened.wasCreated, outcome.runCommands {
            armStartupCommands(of: project, in: opened.session)
        }
        // The user's own open shows its Session, which starts these.
        if case .success(let opened) = result, opened.wasCreated, open.program?.isFocused == false { opened.session.tree.startTerminalsInFront() }
        // After the open: storing reads the file again, which could bring
        // another Project than the one that was just compared.
        if let approval = outcome.approval {
            do {
                try projectStore.recordApproval(id: project.id, approval)
            } catch {
                logger.error("could not store the approval hash: \(String(describing: error), privacy: .public)")
            }
        }
        if case .success(let opened) = result, opened.wasCreated, open.program == nil { takeOldPlaces(by: opened.session, fromCli: open.fromCli) }
        endOpen(openID, with: result)
    }

    /// Arms each non-blank startup command on the Tab it belongs to. The
    /// commands type themselves in once that Tab's shell reports its first
    /// working directory; a shell that does not report one in time puts its
    /// Tab in the waiting state instead (``StartupCommandWaiting``). A command
    /// is typed only in the folder it was approved for: a Tab on this Mac that
    /// isn't there gets the ``StartupCommandNotRun`` mark. Belfry refuses such
    /// a folder itself.
    func armStartupCommands(of project: Project, in session: SessionRuntime) {
        // The server typed them. A second time is the worst that can happen here.
        guard !session.showsWhatRuns else {
            logger.fault("armStartupCommands: refused for a Session on what runs on a server")
            assertionFailure("Batty types nothing into a Session on what runs on a server")
            return
        }
        session.startupCommandsHashRun = project.startupCommandsHash
        session.startupCommandsRanOnServer = session.remoteHome != nil
        let panes = session.tree.allPanes
        for entry in project.startupCommands {
            guard panes.indices.contains(entry.paneIndex),
                  panes[entry.paneIndex].kind == .terminal,
                  panes[entry.paneIndex].tabs.indices.contains(entry.tabIndex) else {
                logger.error("armStartupCommands: no Tab for pane=\(entry.paneIndex, privacy: .public) tab=\(entry.tabIndex, privacy: .public)")
                continue
            }
            let tab = panes[entry.paneIndex].tabs[entry.tabIndex]
            let sink = startupInputSinkFactory?(tab) ?? TerminalViewStateInputSink(tab: tab)
            if let remote = tab.remote {
                armRemoteStartupCommand(entry.command, on: tab, remote: remote, sink: sink)
            } else if let folder = tab.unopenedProjectFolder {
                tab.startupCommandDidNotRun(entry.command, reason: .folder(folder))
            } else {
                let requirement = tab.projectStartFolder.map { StartupFolderRequirement(folder: $0, folders: localFolders) }
                tab.armStartupCommand(entry.command, sink: sink, clock: startupReadinessClock, requirement: requirement)
            }
        }
    }

    /// A Project slot types its command only into a terminal it created: a
    /// reconnected one is still running its program, and an observer can't
    /// type. If it can't be told whether the terminal is new, nothing is typed
    /// either, and the Tab gets the ``StartupCommandNotRun`` mark. The server's
    /// folder, once the stream is live, is the readiness signal; the surface's
    /// own report, or Run Now on the waiting state, also delivers, and the
    /// delivery happens at most once.
    private func armRemoteStartupCommand(_ command: String, on tab: TabRuntime, remote: RemoteTabModel, sink: any TerminalInputSink) {
        remote.whenSlotResolved { [weak self, weak tab, weak remote] resolution in
            guard resolution == .created, let self, let tab, let remote else {
                logger.notice("armStartupCommands: remote slot not created (\(String(describing: resolution), privacy: .public)); not typing its command")
                if resolution == .reconnected, remote?.isNewTerminalUncertain == true {
                    tab?.startupCommandDidNotRun(command, reason: .uncertainTerminal)
                }
                return
            }
            armCreatedRemoteStartupCommand(command, on: tab, remote: remote, sink: sink)
        }
    }

    /// Types `command` into a remote Tab's newly created terminal once its
    /// stream is live and the server has reported its folder.
    func armCreatedRemoteStartupCommand(_ command: String, on tab: TabRuntime, remote: RemoteTabModel, sink: any TerminalInputSink) {
        tab.armStartupCommand(command, sink: sink, clock: startupReadinessClock)
        _ = remote.whenWorkingDirectoryKnown { [weak tab] folder in
            guard folder != nil else { return }
            tab?.runWaitingStartupCommand()
        }
    }
}

extension AppStateStore {
    /// The one action that presents the Open Project picker. A failed
    /// `projects.json` read is retried here, before the sheet's first update,
    /// not from the sheet.
    /// `onServer` presents it for Open Project on Server…, only while the
    /// remote gate is open.
    public func presentProjectPicker(in windowRuntime: WindowRuntime, onServer: Bool = false) {
        projectStore.retryLoadIfNeeded()
        let onServer = onServer && remoteMenuState().isVisible
        if windowRuntime.projectPickerOnServer != onServer { windowRuntime.projectPickerOnServer = onServer }
        // Asked before the sheet exists, so its cards usually have the answers.
        let roots = ProjectPickerModel.rootsOnThisMac(
            projectStore.projects,
            remoteServers: remoteTerminalsEnabled ? remoteServerDirectory.servers : nil,
            localServerKeyHashes: remoteServerDirectory.localServerKeyHashes)
        let localFolders = self.localFolders
        Task { _ = await localFolders.presence(of: Dictionary(uniqueKeysWithValues: roots.map { ($0, FolderReads.waitLimit) })) }
        if !windowRuntime.projectPickerShown { sheetOpens(on: windowRuntime.id) }
        windowRuntime.projectPickerShown = true
    }
}
