// ProjectRunOpener+Restart.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectRunOpener+Restart")

/// A place of a run, and the ended terminal that a Tab here shows in it.
nonisolated struct RunPlace: Sendable, Equatable {
    var runID: String
    var slot: String
    /// Empty when the place never got one, as `RunRestartRequest.replaces` has it.
    var terminal: String
    var isUnstarted: Bool { terminal.isEmpty }
}

/// What the server says of a `RunPlace` now.
nonisolated enum RunPlaceLook: Sendable, Equatable {
    /// Nothing took its terminal's place, as far as this Mac may see (`RunSlot.visible`).
    case ended(RunSlot, RunStatus)
    /// Another terminal is there, running or not: somebody started it again.
    case moved(RunSlot, RunStatus)
    /// Its terminal hasn't exited yet.
    case stillRuns
    /// A terminal runs there that this Mac may not see.
    case hidden
    /// The run has no such place any more.
    case gone
    /// The run isn't running any more.
    case over(startedAgain: Bool)
    case failed(GatewayCallError)

    static func of(_ result: Result<RunStatus, GatewayCallError>, _ place: RunPlace, projectID: String) -> RunPlaceLook {
        switch result {
        case .failure(let error): return ProjectRunOpenState.meansNotFound(error) ? .over(startedAgain: false) : .failed(error)
        case .success(let run):
            guard ProjectRuns.normalizedID(run.projectId) == projectID else { return .failed(.other("another Project's run")) }
            guard run.id.lowercased() == place.runID.lowercased() else { return .over(startedAgain: run.state.isLive) }
            let slot = run.slots.first { $0.slot == place.slot }
            // First, also when all of it has ended since: the user wants to see what became of it.
            if let slot, slot.visible, let terminal = slot.terminal, terminal.lowercased() != place.terminal.lowercased() { return .moved(slot, run) }
            guard run.state == .running else { return .over(startedAgain: false) }
            guard let slot else { return .gone }
            return switch slot.state {
            case .exited, .lost, .empty: .ended(slot, run)
            case .running, .unknown: slot.visible ? .stillRuns : .hidden
            }
        }
    }
}

nonisolated enum RunRestartOutcome: Sendable, Equatable {
    /// The place has a new terminal, this Restart's or another one's.
    case shows(RunSlot, RunStatus)
    /// The server refused, since the place isn't as it was. Nothing was started.
    case changed(RunPlaceLook)
    /// The server can't run the command any more as it was approved. Nothing was sent.
    case cannotRun
    /// This Mac can't tell what is in the place, and the server can't be asked to compare. Nothing was sent.
    case cannotTell
    /// The server didn't do it. Nothing was started.
    case refused(GatewayCallError)
    /// Nobody can say whether it was started, once or not at all. The server's answer was that it
    /// was cut off, or none came.
    case mayHaveStarted
    case unclear(GatewayCallError?)
    /// Nothing was sent.
    case cancelled
}

/// Starts one ended place of a run again (#1135). A Restart without an answer is repeated as a start
/// is, by `mayRepeat(knew:sentAt:_:)`; on any other server it is sent once, and the run is read.
extension ProjectRunOpener {
    func look(at place: RunPlace) async -> RunPlaceLook {
        let answer = await ask(.run(server.target, projectID: projectID))
        return .of(Self.reply(answer) { if case .run(let run) = $0 { run } else { nil } }, place, projectID: projectID)
    }

    /// `slot` is the place as the last look showed it, right before this. `runsCommand`: the user
    /// approved its command. `maySend` is asked right before each copy, with nothing awaited between.
    /// Once it says no, nothing more is sent, and what was sent already is only looked for.
    func restart(_ place: RunPlace, _ slot: RunSlot, runsCommand: Bool, grid: TerminalGrid?, maySend: () -> Bool) async -> RunRestartOutcome {
        let command = runsCommand ? slot.command : nil
        let knew = await knowsRestarts()
        if !slot.visible, knew != true { return .cannotTell }
        let needsPaste = command.map(ProjectRunDefinition.needsPaste) ?? false
        if needsPaste { guard await pastesNow() else { return .cannotRun } }
        // All of it always: an older server ignores what it doesn't know, and an older helper drops it.
        let request = RunRestartRequest(
            commandsHash: command.map { ProjectRuns.commandsHash([(slot.slot, $0)]) }, commands: command == nil && slot.command != nil ? false : nil,
            requestID: UUID().uuidString.lowercased(), replaces: slot.visible ? slot.terminal ?? "" : place.terminal,
            client: clientName, columns: grid.map { Int($0.columns) }, rows: grid.map { Int($0.rows) })
        let sentAt = RemoteSentCreate.Moment(clock)
        var isOpen = false
        var repeats = 0
        while true {
            guard maySend() else { return isOpen ? await read(place, after: ProjectRunOpenState.noAnswer) : .cancelled }
            logger.notice("project run \(self.projectID, privacy: .public) on \(self.server.logLabel, privacy: .public): restarting a place, copy \(repeats + 1, privacy: .public)")
            let answer = await ask(.runRestartSlot(server.target, projectID: projectID, slot: slot.slot, request), limit: limitOfNextCopy())
            switch Self.reply(answer, { if case .run(let run) = $0 { run } else { nil } }) {
            case .success(let run):
                // The answer to a copy says what was then.
                guard repeats == 0 else { return await read(place, after: ProjectRunOpenState.noAnswer) }
                if case .moved(let slot, let run) = RunPlaceLook.of(.success(run), place, projectID: projectID) { return .shows(slot, run) }
                return .unclear(nil)
            case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.interrupted || refusal.code == BelfryErrorCode.internal:
                // An answer, and the server keeps it. The terminal can be there.
                if case .moved(let slot, let run) = await look(at: place) { return .shows(slot, run) }
                return .mayHaveStarted
            case .failure(.runRefused(let refusal)) where Self.meansPlaceChanged(refusal):
                switch await look(at: place) {
                case .moved(let slot, let run): return .shows(slot, run)
                case _ where isOpen: return .unclear(nil)
                case .ended where refusal.reason == RunRefusal.Reason.slotRunning: return .changed(.stillRuns)
                case .ended(let now, _) where !now.visible && refusal.reason == RunRefusal.Reason.slotMoved: return .changed(.hidden)
                case .ended, .failed: return .refused(.runRefused(refusal))
                case let look: return .changed(look)
                }
            case .failure(let error):
                guard isOpen || error.leavesOutcomeOpen else { return .refused(error) }
                isOpen = true
                // A refusal of a copy says nothing of the first one, which can still be on its way.
                let hasNoAnswer = error.leavesOutcomeOpen || ProjectRunOpenState.meansNoAnswer(error)
                guard hasNoAnswer, repeats < ProjectRunOpenState.mostRepeats else { return await read(place, after: error) }
                if repeats > 0 { await clock.sleep(for: Self.pollInterval) }
                guard await mayRepeat(knew: knew, sentAt: sentAt, knowsRestarts) == true else { return await read(place, after: error) }
                // As before the first copy: another server can be there by now.
                if needsPaste { guard await pastesNow() else { return await read(place, after: error) } }
                repeats += 1
            }
        }
    }

    /// Whether a terminal came to the place after a Restart without an answer. It can still be on its way.
    private func read(_ place: RunPlace, after error: GatewayCallError) async -> RunRestartOutcome {
        for poll in 0...ProjectRunOpenState.mostPolls {
            if poll > 0 { await clock.sleep(for: Self.pollInterval) }
            switch await look(at: place) {
            case .moved(let slot, let run): return .shows(slot, run)
            case .ended, .stillRuns, .hidden, .failed: continue
            case .gone, .over: return .unclear(error)
            }
        }
        return .unclear(error)
    }

    private static func meansPlaceChanged(_ refusal: RunRefusal) -> Bool {
        [RunRefusal.Reason.slotMoved, RunRefusal.Reason.slotRunning, RunRefusal.Reason.notRunning].contains(refusal.reason) || refusal.code == BelfryErrorCode.notFound
    }

    /// Whether the server knows a Restart by its id and compares the terminal that it replaces,
    /// asked now: a wrong yes can run the command twice. Nil when it doesn't answer.
    private func knowsRestarts() async -> Bool? {
        guard let passes = await calls.passesRestartGuards() else { return nil }
        guard passes else { return false }
        guard case .success(.info(let info)) = await ask(.info(server.target)) else { return nil }
        return info.offers(ServerCapability.projectsRunsRestartOnce) && info.offers(ServerCapability.projectsRunsRestartReplaces)
    }
}

extension RunRestartOutcome {
    /// Names only: never a server's text, a command or a Tab's name.
    var logName: String {
        switch self {
        case .shows(let slot, _): "the place has a terminal, \(slot.state.rawValue)"
        case .changed: "the place changed"
        case .cannotRun: "can't run the command"
        case .cannotTell: "can't tell"
        case .refused: "refused"
        case .mayHaveStarted: "may have started"
        case .unclear: "unclear"
        case .cancelled: "cancelled"
        }
    }
}
