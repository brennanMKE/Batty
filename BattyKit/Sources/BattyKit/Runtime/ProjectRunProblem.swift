// ProjectRunProblem.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// What the user reads when a Project didn't open on its server, or opened
/// with less than they may expect. Never a server's own text.
public struct ProjectRunProblem: Error, Sendable, Equatable {
    /// The one next step that the alert offers as a button. With `none` the
    /// text names it.
    public enum Step: Sendable, Equatable {
        case none
        case tryAgain
        /// The next open shows the server's sign-in page first.
        case signIn
        /// The Project has to change first.
        case editProject(orOpenWithoutRunning: Bool)
    }

    public var title: String
    public var text: String
    public var step = Step.none
    /// True of every open until somebody changes the server's settings.
    var isLasting = false

    /// For the CLI.
    public var message: String { "\(title) \(text)" }
}

extension ProjectRunProblem {
    private static var nothingDone: String {
        String(localized: "Nothing was opened or started.", comment: "Opening a Project on a server failed; follows the reason")
    }

    private static func devices(_ server: String) -> String {
        String(localized: "You can change that in Belfry on \(server), under Devices.",
               comment: "Follows a sentence about something a server doesn't let this Mac do; Devices is a section in Belfry")
    }

    /// Why an open ended with `outcome`. Nil for an outcome that shows
    /// terminals, or that isn't an end.
    /// `hadEnded`: an earlier open started it, and it was over when this one began.
    static func of(_ outcome: ProjectRunOutcome, project: String, server: String, hadEnded: Bool = false) -> ProjectRunProblem? {
        switch outcome {
        case .running, .older, .notRunning, .noRuns, .cancelled:
            nil
        case .watchOnly(let terminals, let reason):
            terminals.isEmpty ? noneVisible(reason, project: project, server: server) : nil
        case .ending:
            ProjectRunProblem(
                title: String(localized: "\(server) is still ending this Project.", comment: "Opening a Project failed; the argument is a server's name"),
                text: String(localized: "Try again in a moment."), step: .tryAgain)
        case .mayNotStart:
            ProjectRunProblem(title: String(localized: "\(server) doesn't let this Mac create terminals."), text: "\(nothingDone) \(devices(server))")
        case .limit(let error):
            ProjectRunProblem(title: limitText(error, server: server), text: nothingDone, step: .tryAgain)
        case .refused(let refusal):
            refused(refusal, server: server)
        case .startOver:
            ProjectRunProblem(
                title: String(localized: "\u{201C}\(project)\u{201D} kept changing on \(server) while it was opening.",
                              comment: "Opening a Project failed; the arguments are the Project's and the server's name"),
                text: nothingDone, step: .tryAgain)
        case .startedAndEnded where hadEnded:
            ProjectRunProblem(
                title: String(localized: "The Project started on \(server) when you opened it before, and has ended since.",
                              comment: "Opening a Project started nothing; the argument is a server's name"),
                text: String(localized: "Nothing was started now. Open it again to start it once more."))
        case .startedAndEnded:
            ProjectRunProblem(
                title: String(localized: "The Project started on \(server) and has ended already.", comment: "Opening a Project failed; the argument is a server's name"),
                text: String(localized: "Open it again to start it once more."))
        case .interrupted:
            ProjectRunProblem(
                title: String(localized: "\(server) was restarted while it was starting this Project.", comment: "Opening a Project failed; the argument is a server's name"),
                text: String(localized: "Some of its startup commands may have run. Open it again to start it."))
        case .unclear(let error):
            ProjectRunProblem(
                title: unclearText(error, server: server),
                text: String(localized: "Open it again when \(server) answers.", comment: "Follows: Batty got no clear answer from the server, so the Project may have started there"))
        case .helperTooOld:
            // It says to quit and reopen Batty.
            ProjectRunProblem(title: RemoteTerminalError(.helperTooOld, operation: .runs, serverName: server).message, text: nothingDone)
        case .unknownState:
            ProjectRunProblem(
                title: String(localized: "This version of Batty doesn't understand what \(server) says about this Project.", comment: "Opening a Project failed; the argument is a server's name"),
                text: "\(nothingDone) \(String(localized: "Update Batty, then open it again."))")
        case .failed(let error):
            failed(error, server: server)
        }
    }

    /// `error` can be another question's, which says nothing of the start.
    private static func unclearText(_ error: GatewayCallError?, server: String) -> String {
        let shown = error.map { RemoteTerminalError($0, operation: .runStart, serverName: server) }
        guard let shown, shown.kind == .unanswered else {
            return RemoteTerminalError(ProjectRunOpenState.noAnswer, operation: .runStart, serverName: server).message
        }
        return shown.message
    }

    private static func failed(_ error: GatewayCallError, server: String, done: String = nothingDone) -> ProjectRunProblem {
        let shown = RemoteTerminalError(error, operation: .runs, serverName: server)
        if case .signInRequired(let needed) = error, !needed.isTemporary { return ProjectRunProblem(title: shown.message, text: done, step: .signIn) }
        return inSettings(shown, done, server: server) ?? ProjectRunProblem(title: shown.message, text: done, step: .tryAgain)
    }

    /// Nil when trying again can help. A sign-in that the server didn't accept
    /// is a recent one, so an open wouldn't ask for another.
    private static func inSettings(_ error: RemoteTerminalError, _ done: String, server: String) -> ProjectRunProblem? {
        guard error.remedy == .openSettings || error.remedy == .signIn else { return nil }
        return ProjectRunProblem(title: error.message, text: "\(done) \(String(localized: "Look at \(server) in Settings, under Remote Terminals.", comment: "Opening a Project failed because of the pairing with this server, or the sign-in to it"))")
    }

    private static func refused(_ refusal: RunRefusal, server: String) -> ProjectRunProblem {
        // `.runs`: a start's error would say that it may have started, and
        // here it is known that nothing of it runs.
        let shown = RemoteTerminalError(.runRefused(refusal), operation: .runs, serverName: server)
        let done = String(localized: "Nothing was opened.")
        return inSettings(shown, done, server: server) ?? ProjectRunProblem(
            title: shown.message, text: done,
            step: shown.kind == .folderMissing ? .editProject(orOpenWithoutRunning: false) : .tryAgain)
    }

    private static func limitText(_ error: GatewayCallError, server: String) -> String {
        let shown = if case .belfry(.limit) = error { error } else { GatewayCallError.belfry(.limit(.atCapacity)) }
        return RemoteTerminalError(shown, operation: .create, serverName: server).message
    }

    private static func noneVisible(_ reason: ProjectRunWatchReason, project: String, server: String) -> ProjectRunProblem {
        if reason == .unprovenTerminals {
            return ProjectRunProblem(
                title: String(localized: "A program on \(server) started terminals for \u{201C}\(project)\u{201D}, so Batty can't start it there.",
                              comment: "Opening a Project failed; the arguments are the server's and the Project's name"),
                text: "\(nothingDone) \(String(localized: "End those terminals on \(server), then open it again."))")
        }
        return hidden(project: project, server: server)
    }

    /// It runs, and this Mac may see none of it.
    static func hidden(project: String, server: String) -> ProjectRunProblem {
        ProjectRunProblem(
            title: String(localized: "\u{201C}\(project)\u{201D} is running on \(server), but \(server) doesn't let this Mac see its terminals.",
                          comment: "Opening a Project failed; the arguments are the Project's name and the server's, twice"),
            text: "\(nothingDone) \(devices(server))")
    }

    /// Its last program ended while it was opening.
    static func hasEnded(server: String) -> ProjectRunProblem {
        ProjectRunProblem(
            title: String(localized: "This Project has just ended on \(server).", comment: "Opening a Project failed; the argument is a server's name"),
            text: String(localized: "Open it again to start it."))
    }

    // MARK: - Attach, which never starts anything

    /// Why an attach to `project` ended with `outcome`. Nil for one that shows
    /// terminals, and for a cancelled one. `isSaved`: this Mac has the Project.
    static func ofAttach(_ outcome: ProjectRunOutcome, project: String, server: String, isSaved: Bool) -> ProjectRunProblem? {
        switch outcome {
        case .notRunning, .noRuns, .watchOnly([], .unprovenTerminals): notRunning(project: project, server: server, isSaved: isSaved)
        // Settings don't list it any more.
        case .failed(.notPaired):
            ProjectRunProblem(
                title: String(localized: "This Mac isn't paired with \(server)."),
                text: "\(nothingDone) \(String(localized: "You can pair them again in Settings, under Remote Terminals.", comment: "Attaching to a running Project failed, since its server was unpaired"))")
        default: of(outcome, project: project, server: server)
        }
    }

    static func notRunning(project: String, server: String, isSaved: Bool) -> ProjectRunProblem {
        ProjectRunProblem(
            title: String(localized: "\u{201C}\(project)\u{201D} isn't running on \(server) any more.", comment: "Attaching to a running Project failed; the arguments are the Project's and the server's name"),
            text: isSaved
                ? String(localized: "Nothing was started. Open the Project to start it.")
                : String(localized: "Nothing was started. Start it on a Mac that has this Project.", comment: "Attaching to a Project that isn't saved on this Mac failed, since it ended"))
    }

    static func attachNotShown(server: String) -> ProjectRunProblem {
        ProjectRunProblem(title: notShown(server: server).title, text: String(localized: "Nothing was started."), step: .tryAgain)
    }

    /// It started, or runs, and there is no Session to show it.
    static func notShown(server: String) -> ProjectRunProblem {
        ProjectRunProblem(
            title: String(localized: "The Project is running on \(server), but Batty couldn't show it.", comment: "Opening a Project failed; the argument is a server's name"),
            text: String(localized: "Open it again to see it."))
    }

    /// Cancelled after the start was sent.
    static func mayStillStart(server: String) -> ProjectRunProblem {
        ProjectRunProblem(
            title: String(localized: "The Project may still start on \(server).", comment: "After Cancel, or when time ran out, while a Project was starting on this server"),
            text: String(localized: "Open it again to see it."))
    }

    // MARK: - End Project

    private static var nothingEnded: String {
        String(localized: "Nothing was ended.", comment: "Ending a Project on a server failed; follows the reason")
    }

    /// What the user reads after End Project. Nil when all of it ended, or the user cancelled.
    static func ofEnd(_ outcome: ProjectRunEndOutcome, project: String, server: String) -> ProjectRunProblem? {
        switch outcome {
        case .ended, .cancelled: nil
        case .partly(_, let remaining): stillRuns(remaining, project: project, server: server)
        case .notRunning: ProjectRunProblem(title: notRunning(project: project, server: server, isSaved: true).title, text: nothingEnded)
        case .withoutRun:
            ProjectRunProblem(
                title: String(localized: "\u{201C}\(project)\u{201D} can't be ended as a whole on \(server).", comment: "The arguments are the Project's and the server's name"),
                text: String(localized: "End its terminals one by one in Remote Terminals, or open the Project first."))
        case .mayNotEnd:
            ProjectRunProblem(
                title: String(localized: "\(server) doesn't let this Mac end this Project's terminals.", comment: "End Project failed; the argument is a server's name"),
                text: "\(nothingEnded) \(devices(server))")
        case .ending: of(.ending, project: project, server: server)
        case .unclear:
            ProjectRunProblem(
                title: RemoteTerminalError(ProjectRunOpenState.noAnswer, operation: .runEnd, serverName: server).message,
                text: String(localized: "Nothing more was sent. Look again when \(server) answers.", comment: "Follows: Batty got no clear answer from the server, so the Project may have ended there"))
        case .failed(let why): endFailed(why, project: project, server: server)
        }
    }

    private static func endFailed(_ outcome: ProjectRunOutcome, project: String, server: String) -> ProjectRunProblem {
        switch outcome {
        case .failed(let error), .limit(let error): failed(error, server: server, done: nothingEnded)
        case .refused(let refusal): failed(.runRefused(refusal), server: server, done: nothingEnded)
        case .helperTooOld: ProjectRunProblem(title: RemoteTerminalError(.helperTooOld, operation: .runs, serverName: server).message, text: nothingEnded)
        case .startOver:
            ProjectRunProblem(
                title: String(localized: "\u{201C}\(project)\u{201D} keeps changing on \(server).", comment: "End Project failed; the arguments are the Project's and the server's name"),
                text: nothingEnded, step: .tryAgain)
        default:
            ProjectRunProblem(
                title: String(localized: "This version of Batty doesn't understand what \(server) says about this Project.", comment: "Opening a Project failed; the argument is a server's name"),
                text: "\(nothingEnded) \(String(localized: "Update Batty, then try again."))")
        }
    }

    private static func stillRuns(_ remaining: ProjectRunEndOutcome.Remaining, project: String, server: String) -> ProjectRunProblem {
        let (count, names) = (remaining.count, remaining.names.formatted(.list(type: .and, width: .narrow)))
        let title = switch (count == 1, names.isEmpty) {
        case (true, true): String(localized: "1 terminal of \u{201C}\(project)\u{201D} still runs on \(server).", comment: "After End Project; the arguments are the Project's and the server's name")
        case (true, false): String(localized: "1 terminal of \u{201C}\(project)\u{201D} still runs on \(server): \(names).", comment: "After End Project; the arguments are the Project's, the server's and the terminal's name")
        case (false, true): String(localized: "\(count) terminals of \u{201C}\(project)\u{201D} still run on \(server).", comment: "After End Project; the arguments are a number, the Project's and the server's name")
        case (false, false): String(localized: "\(count) terminals of \u{201C}\(project)\u{201D} still run on \(server): \(names).", comment: "After End Project; the arguments are a number, the Project's and the server's name, and a list of terminals' names")
        }
        let text = switch (remaining.mayNotEnd, count == 1) {
        case (true, true): String(localized: "\(server) doesn't let this Mac end it.", comment: "After End Project: about the one terminal that still runs")
        case (true, false): String(localized: "\(server) doesn't let this Mac end them.", comment: "After End Project: about the terminals that still run")
        case (false, true): String(localized: "\(server) couldn't end it.", comment: "After End Project: about the one terminal that still runs")
        case (false, false): String(localized: "\(server) couldn't end them.", comment: "After End Project: about the terminals that still run")
        }
        return ProjectRunProblem(title: title, text: text)
    }

    /// The server was told to end them, and they take longer than its signals should.
    static func notEndedYet(_ names: [String], server: String) -> ProjectRunProblem {
        let list = names.map { "\u{201C}\($0)\u{201D}" }.formatted(.list(type: .and, width: .narrow))
        return names.count == 1
            ? ProjectRunProblem(
                title: String(localized: "\(list) hasn't ended yet on \(server).", comment: "After End Project; the arguments are a terminal's name in quotation marks and a server's name"),
                text: String(localized: "\(server) was told to end it. If it stays, look for it in Remote Terminals."))
            : ProjectRunProblem(
                title: String(localized: "\(list) haven't ended yet on \(server).", comment: "After End Project; the arguments are terminals' names in quotation marks and a server's name"),
                text: String(localized: "\(server) was told to end them. If they stay, look for them in Remote Terminals."))
    }

    // MARK: - Restart

    private static var nothingStarted: String { String(localized: "Nothing was started.") }

    /// What the user reads after Restart, or after Start for a Tab that never had a terminal
    /// (`isFirst`). Nil when the Tab shows a terminal, or the user cancelled.
    static func ofRestart(_ outcome: RunRestartOutcome, tab: String, project: String = "", server: String, isSaved: Bool = true, isFirst: Bool = false) -> ProjectRunProblem? {
        switch outcome {
        case .shows, .cancelled, .cannotRun: nil
        case .changed(.hidden) where isFirst:
            ProjectRunProblem(
                title: String(localized: "This Tab was started on \(server), which doesn't let this Mac see its terminal.", comment: "Start of a Tab that never started failed; the argument is a server's name"),
                text: "\(nothingStarted) \(devices(server))")
        case .mayHaveStarted where isFirst, .unclear where isFirst:
            ProjectRunProblem(
                title: String(localized: "The terminal may have started on \(server).", comment: "Start of a Tab that never started got no clear answer; the argument is a server's name"),
                text: String(localized: "Choose Start again to look.", comment: "Follows: the terminal of a Tab may have started on a server; Start is a menu item, which asks the server first"))
        case .changed(let look): placeChanged(look, project: project, server: server, isSaved: isSaved)
        case .cannotTell:
            ProjectRunProblem(
                title: String(localized: "\(server) doesn't say any more which terminal \u{201C}\(tab)\u{201D} had, so Batty can't restart it.",
                              comment: "Restart of a Tab failed; the arguments are a server's and a Tab's name"),
                text: "\(nothingStarted) \(String(localized: "Open a new Tab instead."))")
        case .refused(let error): restartRefused(error, server: server)
        case .mayHaveStarted:
            ProjectRunProblem(
                title: String(localized: "The terminal may have started again on \(server).", comment: "Restart of a Tab was cut off; the argument is a server's name"),
                text: lookAgain)
        case .unclear(let error):
            // Another question's error says nothing of the Restart.
            ProjectRunProblem(
                title: RemoteTerminalError(error.flatMap { $0.leavesOutcomeOpen ? $0 : nil } ?? ProjectRunOpenState.noAnswer, operation: .runRestart, serverName: server).message,
                text: lookAgain)
        }
    }

    private static var lookAgain: String {
        String(localized: "Choose Restart again to look.", comment: "Follows: the terminal of a Tab may have started again on a server; Restart is a menu item, which asks the server first")
    }

    private static func placeChanged(_ look: RunPlaceLook, project: String, server: String, isSaved: Bool) -> ProjectRunProblem? {
        switch look {
        case .ended, .moved: nil
        case .stillRuns:
            ProjectRunProblem(
                title: String(localized: "This terminal hasn't ended yet on \(server).", comment: "Restart of a Tab failed; the argument is a server's name"),
                text: "\(nothingStarted) \(String(localized: "Try again in a moment."))", step: .tryAgain)
        case .hidden:
            ProjectRunProblem(
                title: String(localized: "This Tab was started again on \(server), which doesn't let this Mac see its terminal.", comment: "Restart of a Tab failed; the argument is a server's name"),
                text: "\(nothingStarted) \(devices(server))")
        case .gone:
            ProjectRunProblem(title: String(localized: "This Tab isn't part of the Project any more."), text: nothingStarted)
        case .over(false):
            isSaved
                ? ProjectRunProblem(
                    title: notRunning(project: project, server: server, isSaved: true).title,
                    text: "\(nothingStarted) \(String(localized: "Choose File \u{203A} Start Project Again.", comment: "Follows: Nothing was started; File › Start Project Again is a menu item"))")
                : notRunning(project: project, server: server, isSaved: false)
        case .over(true):
            ProjectRunProblem(
                title: String(localized: "\u{201C}\(project)\u{201D} was started again on \(server).", comment: "Restart of a Tab failed; the arguments are the Project's and the server's name"),
                text: isSaved
                    ? "\(nothingStarted) \(String(localized: "Open the Project to see it."))"
                    : "\(nothingStarted) \(String(localized: "Choose File \u{203A} Attach Project to see it.", comment: "File › Attach Project is a menu item"))")
        case .failed(let error): restartRefused(error, server: server)
        }
    }

    private static func restartRefused(_ error: GatewayCallError, server: String) -> ProjectRunProblem {
        switch error {
        case .runRefused(let refusal) where refusal.code == BelfryErrorCode.notPermitted && refusal.terminals == nil && !isAboutThisMac(refusal):
            ProjectRunProblem(title: String(localized: "\(server) doesn't let this Mac create terminals."), text: "\(nothingStarted) \(devices(server))")
        case .belfry(.limit): ProjectRunProblem(title: limitText(error, server: server), text: nothingStarted, step: .tryAgain)
        case .runRefused(let refusal) where [BelfryErrorCode.limitReached, BelfryErrorCode.rateLimited, BelfryErrorCode.atCapacity].contains(refusal.code):
            ProjectRunProblem(title: limitText(error, server: server), text: nothingStarted, step: .tryAgain)
        case .runRefused(let refusal) where RemoteTerminalError(.runRefused(refusal), operation: .runs, serverName: server).kind == .folderMissing:
            ProjectRunProblem(title: String(localized: "The folder doesn't exist on \(server).", comment: "Why a Tab of a Project couldn't start; the argument is a server's name"), text: nothingStarted)
        case .helperTooOld: ProjectRunProblem(title: RemoteTerminalError(.helperTooOld, operation: .runs, serverName: server).message, text: nothingStarted)
        default: failed(error, server: server, done: nothingStarted)
        }
    }

    /// The server's word about the pairing or its owner, and not about terminals.
    private static func isAboutThisMac(_ refusal: RunRefusal) -> Bool {
        RemoteTerminalError(.runRefused(refusal), operation: .runs, serverName: "").kind != .notPermitted
    }

    // MARK: - Start Project Again

    /// Why Start Project Again ended with `outcome`: as for an open, except that a click on the same
    /// item looks what became of it. Nil for an outcome that isn't an end. `isOpen`: an Open brought
    /// it back, and there may be no Session with that item.
    static func ofStartAgain(_ outcome: ProjectRunOutcome, project: String, server: String, hadEnded: Bool = false, isSaved: Bool = true, isOpen: Bool = false) -> ProjectRunProblem? {
        guard var problem = of(outcome, project: project, server: server, hadEnded: hadEnded) else { return nil }
        switch outcome {
        // The next Open looks, as the texts of an open say.
        case .unclear where isOpen, .interrupted where isOpen, .startedAndEnded where isOpen: break
        case .unclear: problem.text = lookAtStartAgain
        case .interrupted:
            problem.text = String(localized: "Some of its startup commands may have run. Choose File \u{203A} Start Project Again to start it.",
                                  comment: "Follows: a server was restarted while it was starting a Project; File › Start Project Again is a menu item")
        // Nothing is kept of it, so without the saved Project there is nothing to start.
        case .startedAndEnded:
            problem.text = [hadEnded ? String(localized: "Nothing was started now.") : nil,
                            isSaved ? String(localized: "Choose File \u{203A} Start Project Again to start it once more.", comment: "Follows: a Project started on a server and has ended; File › Start Project Again is a menu item") : nil]
                .compactMap(\.self).joined(separator: " ")
        // The folder is the one that the run was started in.
        case .refused: if case .editProject = problem.step { problem.step = .none }
        default: break
        }
        return problem
    }

    /// Cancelled after the start was sent.
    static func mayHaveStartedAgain(server: String) -> ProjectRunProblem {
        ProjectRunProblem(title: mayStillStart(server: server).title, text: lookAtStartAgain)
    }

    private static var lookAtStartAgain: String {
        String(localized: "Choose File \u{203A} Start Project Again to look.", comment: "Follows: a Project may have started on a server; File › Start Project Again is a menu item, which asks the server first")
    }

    /// For a `batty` call, which nobody asks which start it means.
    static func startedAsSaved(project: String, server: String, ranWithoutCommands: Bool) -> ProjectRunProblem {
        ProjectRunProblem(title: ProjectChangedRequest.title(project: project, server: server, ranWithoutCommands: ranWithoutCommands),
                          text: String(localized: "It was started as it is saved now.", comment: "Follows: a Project was changed since it started on a server"))
    }

    /// Both, in one.
    func followed(by other: ProjectRunProblem?) -> ProjectRunProblem {
        guard let other else { return self }
        var both = self
        both.text = "\(text) \(other.message)"
        return both
    }

    // MARK: - What can't be started

    static func cannotStart(_ problem: ProjectRunDefinition.Problem, project: Project, server: String) -> ProjectRunProblem {
        func edit(_ title: String, withoutRunning: Bool = false) -> ProjectRunProblem {
            ProjectRunProblem(title: title, text: nothingDone, step: .editProject(orOpenWithoutRunning: withoutRunning))
        }
        switch problem {
        case .commandTooLong(let tab, let most):
            return edit(String(localized: "The startup command of \(name(tab)) is too long to run on \(server). It can have \(most) bytes.",
                               comment: "The arguments are a Tab's name in quotation marks, a server's name and a number"), withoutRunning: true)
        case .commandHasTabCharacter(let tab):
            return edit(String(localized: "The startup command of \(name(tab)) has a tab character, which can't be typed on \(server). Use spaces.",
                               comment: "The arguments are a Tab's name in quotation marks and a server's name"), withoutRunning: true)
        case .folder:
            return edit(String(localized: "\(server) can't use this Project's Remote folder.", comment: "Opening a Project failed; the argument is a server's name"))
        case .tooManyTabs(let count):
            return edit(String(localized: "This Project has \(count) Tabs. \(server) can start \(BelfryProject.maxTabs).", comment: "Opening a Project failed; the arguments are a number, a server's name and a number"))
        case .tooLarge:
            return edit(String(localized: "This Project is too large to start on \(server). Shorten its startup commands.", comment: "Opening a Project failed; the argument is a server's name"), withoutRunning: true)
        case .refused(_, let tab?):
            return edit(String(localized: "\(server) can't use the name, folder or startup command of \(name(tab)).", comment: "Opening a Project failed; the arguments are a server's name and a Tab's name in quotation marks"))
        case .refused(_, nil), .noServer, .noTerminalTabs:
            return edit(String(localized: "\(server) can't use this Project as it is saved.", comment: "Opening a Project failed; the argument is a server's name"))
        }
    }

    private static func name(_ tab: ProjectRunDefinition.TabReference) -> String {
        "\u{201C}\(tabName(title: tab.title, tab: tab.tab))\u{201D}"
    }

    private static func tabName(title: String?, tab: Int) -> String { title ?? "Tab \(tab + 1)" }

    // MARK: - What to know about a Session that did open

    /// Tabs of a start that the server couldn't make. Nil when it made all.
    static func notStarted(_ results: [GatewayRunSlotResult], of definition: ProjectRunDefinition, server: String) -> ProjectRunProblem? {
        let names = definition.origins.map { origin in
            (origin.slot, tabName(title: definition.project.tabs.first { $0.id == origin.slot }?.title, tab: origin.tab))
        }
        return notStarted(results, names: Dictionary(names, uniquingKeysWith: { first, _ in first }), server: server)
    }

    /// `names` are by place.
    static func notStarted(_ results: [GatewayRunSlotResult], names: [String: String], server: String) -> ProjectRunProblem? {
        let missing = results.filter(Self.isMissing)
        guard let first = missing.first else { return nil }
        let names = missing.compactMap { names[$0.slot] }
        let reason = RemoteTabStatusText.notStartedReason(error(of: first), server: server)
        return ProjectRunProblem(
            title: String(localized: "\(missing.count) of \(results.count) Tabs couldn't start on \(server): \(names.formatted(.list(type: .and, width: .narrow))).",
                          comment: "The arguments are two numbers, a server's name and a list of Tab names"),
            text: "\(reason) \(String(localized: "The other Tabs are open."))")
    }

    private static func isMissing(_ result: GatewayRunSlotResult) -> Bool { result.terminal == nil && result.status != 201 }

    private static func error(of result: GatewayRunSlotResult) -> GatewayCallError {
        .runRefused(RunRefusal(error: result.error?.error ?? "", code: result.error?.code ?? BelfryErrorCode.internal))
    }

    /// Why each place that got no terminal didn't, for its Tab.
    static func errors(of results: [GatewayRunSlotResult]) -> [String: GatewayCallError] {
        Dictionary(results.filter(isMissing).map { ($0.slot, error(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// Some of the Project's terminals aren't shown, or can only be watched.
    static func limitedView(notShown: RunAttachPlan.NotShown, watches: Bool, reason: ProjectRunWatchReason?, server: String) -> ProjectRunProblem? {
        if notShown.hiddenFromThisMac > 0 {
            return ProjectRunProblem(
                title: String(localized: "\(server) doesn't let this Mac see all of this Project's terminals.", comment: "A Project opened with less than it has; the argument is a server's name"),
                text: devices(server), isLasting: true)
        }
        if watches {
            return ProjectRunProblem(
                title: String(localized: "\(server) doesn't let this Mac control another Mac's terminals.", comment: "A Project opened and some of its terminals can only be watched; the argument is a server's name"),
                text: devices(server), isLasting: true)
        }
        if reason == .unprovenTerminals {
            return ProjectRunProblem(
                title: String(localized: "A program on \(server) started more terminals for this Project.", comment: "A Project opened without some of its terminals; the argument is a server's name"),
                text: String(localized: "They aren't shown here. Look for them in Remote Terminals."))
        }
        return nil
    }
}
