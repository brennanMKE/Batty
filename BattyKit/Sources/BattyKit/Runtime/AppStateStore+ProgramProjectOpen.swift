// AppStateStore+ProgramProjectOpen.swift

import BattyChannelCore
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramProjectOpen")

/// The program in a remote terminal that asked for an open (`project.open`).
@MainActor
final class ProgramOpenOrigin {
    let requestID: UUID
    /// The asking Tab. Its Window is the one that the Project opens in.
    let tabID: UUID
    let server: RemoteServerRef
    let clock: any SchedulingClock
    /// The Project as the first look found it.
    let project: Project
    fileprivate(set) var openID: UUID?
    /// What the program is told. Whatever ends the open early sets it.
    var outcome: RemoteRequestOutcome?
    /// The server was told to start the Project.
    var wasSent = false
    /// How many of its Panes and Tabs count against the limit already.
    fileprivate var counted = 0
    fileprivate(set) var isFocused = false

    init(requestID: UUID, tabID: UUID, server: RemoteServerRef, clock: any SchedulingClock, project: Project) {
        self.requestID = requestID
        self.tabID = tabID
        self.server = server
        self.clock = clock
        self.project = project
    }

    /// Where an open of the user's would show something and wait for them.
    enum Question {
        case approval, start, signIn
    }
}

/// `project.list` and `project.open`: a program in a remote terminal sees and opens the saved Projects
/// that the user has opened on its own server or saved from a Session there, and learns nothing of any other, also not that there are some.
///
/// The open is `requestOpenProject` with a `ProgramOpenOrigin`. With one it never asks the user, joins
/// no other open, brings no window forward and closes nothing, and everything that let the request
/// through is looked at again in the turn in which something is started or shown.
extension AppStateStore {
    static let projectsUnreadable = "Batty can't read its Projects"
    private static let changedMeanwhile = "the Project was changed meanwhile, so nothing was opened"

    static func text(of question: ProgramOpenOrigin.Question, server: String) -> String {
        switch question {
        case .approval: "its startup commands aren't approved; ask the user to open it once in Batty"
        case .start: "the user has to decide how it starts; ask them to open it in Batty"
        case .signIn: ProgramProjectRule.signIn(server: server)
        }
    }

    // MARK: - Which Projects

    /// Why no Project can be looked up for `server` now, whether there are any or not.
    private func problemOfProjects(for server: RemoteServerRef) -> String? {
        if projectFileProblemForXPC() != nil { return Self.projectsUnreadable }
        guard remoteServerDirectory.servers.contains(where: { $0.pin == server.pin }) else {
            return "Batty isn't ready to open Projects on \(server.name); try again in a moment"
        }
        return nil
    }

    /// Reads no folder of this Mac: with a paired server the place is known without one.
    private func programProblem(of project: Project, on server: RemoteServerRef) -> ProgramProjectRule.Problem? {
        let opening = project.opening(on: ProjectServerChoice.remote(for: project, on: server))
        let isElsewhere = remoteServerDirectory.ownServerKeyHashes.contains(server.pin) || folderDecidingWhereItOpens(opening) != nil
        return ProgramProjectRule.problem(
            project: project, target: isElsewhere ? nil : try? projectOpenTarget(for: opening, presence: { _ in .missing }),
            hasRemoteViews: projectViewsReadServers, pin: server.pin)
    }

    private func programProjects(for server: RemoteServerRef) -> [Project] {
        projectStore.projects.filter { programProblem(of: $0, on: server) != .elsewhere }
    }

    // MARK: - List

    enum ProgramProjectListing {
        case listed(ChannelProjectList), failed(String)
    }

    /// Built field by field from the Projects that count.
    func programProjectList(for server: RemoteServerRef) -> ProgramProjectListing {
        if let problem = problemOfProjects(for: server) { return .failed(problem) }
        let sessions = windows.flatMap(\.sessions)
        let projects = programProjects(for: server).map { project in
            ChannelProjectList.Project(
                id: project.id,
                name: Self.programName(of: project),
                folder: ChannelText.clip(ChannelText.clean(ProjectServerChoice.remote(for: project, on: server).rootPath), to: ChannelLimits.serverFolder),
                color: "\(project.color)",
                symbol: ChannelText.clip(ChannelText.clean(project.customSymbolName ?? project.symbol.rawValue), to: ChannelLimits.symbolName),
                panes: project.layout.paneCount,
                isOpen: sessions.contains { Self.isFocusable($0, projectID: project.id, onServerPin: server.pin) },
                opens: programProblem(of: project, on: server) == nil)
        }
        return .listed(ChannelProjectList(projects: projects, server: server.name).fitted())
    }

    private static func programName(of project: Project) -> String {
        ChannelText.clip(ChannelText.clean(project.name), to: ChannelLimits.projectName)
    }

    // MARK: - Open

    func prepareProgramProjectOpen(_ name: String, requestID: UUID, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let remote = location.tab.remote else { return .unsupported }
        let server = remote.server
        if let problem = problemOfProjects(for: server) { return .failed(problem) }
        let named = programProjects(for: server).filter { Self.isNamed($0, by: name) }
        // One answer for a Project that wasn't opened there and one that doesn't exist.
        guard let project = named.first else { return .invalid("name") }
        guard named.count == 1 else { return .failed("more than one Project has that name; use its id") }
        if let refusal = refusal(for: programProblem(of: project, on: server)) { return .failed(refusal) }

        let origin = ProgramOpenOrigin(requestID: requestID, tabID: location.tab.id, server: server, clock: remote.requestOffers.clock, project: project)
        return .perform { [weak self] finish in
            guard let self else { return finish(.failed(nil)) }
            // With its own server named, only a Session on that server counts as open.
            requestOpenProject(id: project.id, onServer: ProjectServerChoice.remote(for: project, on: server), program: origin) { [weak self] result in
                guard let self else { return finish(.failed(nil)) }
                let outcome = outcome(of: result, for: origin)
                logger.notice("program project open: tab=\(origin.tabID, privacy: .public) project=\(origin.project.id, privacy: .public) opened=\((try? result.get()) != nil, privacy: .public)")
                finish(outcome)
            }
        }
    }

    private func refusal(for problem: ProgramProjectRule.Problem?) -> String? {
        switch problem {
        case nil: nil
        case .elsewhere: Self.changedMeanwhile
        case .viewsOfThisMac: "it has views of this Mac; ask the user to open it in Batty"
        }
    }

    private func outcome(of result: Result<ProjectOpenResult, Error>, for origin: ProgramOpenOrigin) -> RemoteRequestOutcome {
        switch result {
        case .success(let opened):
            return .ok(try? ChannelJSON(encoding: ChannelProjectOpened(
                id: origin.project.id, name: Self.programName(of: origin.project), created: opened.wasCreated, focused: origin.isFocused, note: Self.note(on: opened, pin: origin.server.pin))), message: nil)
        case .failure(let error):
            if let outcome = origin.outcome { return outcome }
            // The error's own text can have a folder of this Mac.
            if case ProjectOpenError.cancelled = error, let refusal = programRefusal(of: origin) { return refusal }
            return .failed("Batty couldn't open it on \(origin.server.name)" + (origin.wasSent ? "; it may run there" : ""))
        }
    }

    static let nothingRuns = "none of its terminals runs now"
    static let notAllUsable = "some of its terminals didn't start, aren't shown, or can only be watched in Batty"

    /// The user sees this in the Session. Fixed texts: the open's own note speaks of "this Mac".
    private static func note(on opened: ProjectOpenResult, pin: String) -> String? {
        let tabs = opened.session.tree.allPanes.flatMap { visibleTabs(in: $0, pin: pin) }
        if !tabs.isEmpty, !tabs.contains(where: { $0.remote?.connection.isConnectedOrConnecting == true }) { return nothingRuns }
        return opened.note == nil ? nil : notAllUsable
    }

    // MARK: - While it opens

    func beginProgramOpen(_ origin: ProgramOpenOrigin?, as openID: UUID) { origin?.openID = openID }

    /// Why the open may not go on: what let the request through doesn't hold any more.
    func programRefusal(of origin: ProgramOpenOrigin) -> RemoteRequestOutcome? {
        let server = origin.server
        guard RemoteHostRequestPolicyStore.programPolicy(pin: server.pin, defaults: preferences) != .never else { return .declined }
        guard !isQuitting(), let tab = controllingLocation(ofTab: origin.tabID)?.tab, tab.remote?.server.pin == server.pin else {
            return .failed("Batty stopped controlling this terminal meanwhile, so nothing was opened")
        }
        guard let project = projectStore.project(id: origin.project.id), ProgramProjectRule.isSameDefinition(origin.project, project) else {
            return .failed(Self.changedMeanwhile)
        }
        return refusal(for: programProblem(of: project, on: server)).map { .failed($0) }
    }

    /// True when `openID` isn't a program's, or may go on.
    func programMayGoOn(_ openID: UUID) -> Bool {
        pendingStartupOpens[openID]?.program.flatMap(programRefusal) == nil
    }

    /// Ends a program's open that may not go on. False for any other.
    func endedProgramOpen(_ openID: UUID) -> Bool {
        guard let program = pendingStartupOpens[openID]?.program, let refusal = programRefusal(of: program) else { return false }
        endProgramOpen(openID, with: refusal)
        return true
    }

    /// A program's open never asks the user. Where it would, it ends and says what they can do. False
    /// for any other open.
    func endedInsteadOfAsking(_ question: ProgramOpenOrigin.Question, _ openID: UUID) -> Bool {
        guard let program = pendingStartupOpens[openID]?.program else { return false }
        endProgramOpen(openID, with: .failed(Self.text(of: question, server: program.server.name)))
        return true
    }

    private func endProgramOpen(_ openID: UUID, with outcome: RemoteRequestOutcome) {
        pendingStartupOpens[openID].flatMap(\.program).map { note(outcome, for: $0) }
        cancelProjectOpen(id: openID)
    }

    private func note(_ outcome: RemoteRequestOutcome, for origin: ProgramOpenOrigin) {
        guard case .failed(let why?) = outcome, let server = origin.openID.flatMap(serverStarting) else {
            origin.outcome = outcome
            return
        }
        origin.outcome = .failed("\(why); it may still start on \(server)")
    }

    /// What the server's answer means for the program, if it is one's open.
    func noteForProgram(_ outcome: ProjectRunOutcome, openID: UUID) {
        guard let program = pendingStartupOpens[openID]?.program, program.outcome == nil else { return }
        program.outcome = ProgramProjectRule.text(of: outcome, server: program.server.name).map { .failed($0) }
    }

    /// The request was withdrawn, its terminal is gone, or its server may ask for nothing any more.
    func endProgramOpens(with outcome: RemoteRequestOutcome? = nil, where matches: (ProgramOpenOrigin) -> Bool) {
        for (id, open) in pendingStartupOpens {
            guard let program = open.program, matches(program) else { continue }
            program.outcome = outcome ?? program.outcome
            cancelProjectOpen(id: id)
        }
    }

    // MARK: - Its Panes and Tabs

    /// Counts what an open is about to make, all of it or nothing. False, with why, when the server has
    /// to wait. `count` is all that the open makes, so what it was counted for before isn't counted
    /// again. Once the server was told to start it, it is only counted: it runs, and is shown.
    func countsForProgram(_ count: Int, _ origin: ProgramOpenOrigin?) -> Bool {
        guard let origin, count > origin.counted else { return true }
        let more = count - origin.counted
        if origin.counted == 0, let seconds = programSplitWait(for: more, pin: origin.server.pin, clock: origin.clock) {
            origin.outcome = Self.tooManySplits(seconds)
            return false
        }
        noteProgramSplits(more, pin: origin.server.pin, clock: origin.clock)
        origin.counted = count
        return true
    }

    /// The server's own arrangement can have other views than the saved Project.
    func mayShowForProgram(_ layout: ProjectLayout, _ origin: ProgramOpenOrigin?) -> Bool {
        guard let origin else { return true }
        if ProgramProjectRule.readsThisMac(layout, hasRemoteViews: projectViewsReadServers), let why = refusal(for: .viewsOfThisMac) {
            note(.failed(why), for: origin)
            return false
        }
        return countsForProgram(ProgramProjectRule.size(of: layout), origin)
    }

    // MARK: - Its Window

    /// Where an open makes a Session: in the Window of the asking Tab, or the one of the user's own opens.
    func projectWindow(for origin: ProgramOpenOrigin?) -> WindowRuntime? {
        guard let origin else { return defaultTargetWindow() }
        return windows.first { $0.locate(tabID: origin.tabID) != nil }
    }

    /// Selects `session` for a program, only if that takes no key from anywhere but its server.
    func selectForProgram(_ session: SessionRuntime, in window: WindowRuntime, _ origin: ProgramOpenOrigin) {
        guard window.selectedSessionID != session.id else {
            origin.isFocused = true
            return
        }
        let pin = origin.server.pin
        guard Self.computer(of: session.focusedPaneAnyKind) == pin, programMayMoveFocus(pin, in: window),
              admitsProgramFocus(pin: pin, clock: origin.clock) else { return }
        origin.isFocused = focusSession(id: session.id, activates: false) == .focused
    }
}
