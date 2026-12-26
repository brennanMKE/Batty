// ProjectRunOpenStep.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// What to do next about a Project that opens on a server: ask it something, or stop with an outcome.
nonisolated enum ProjectRunOpenStep: Sendable, Equatable {
    case ask(Question)
    case done(ProjectRunOutcome)

    enum Question: Sendable, Equatable {
        case run
        case terminals
        /// Send the start, always the same one.
        case start
        /// May the same start be sent again now? Only if the server is sure to know it by its id.
        case mayRepeat
        /// Have the server take the Project's running terminals into a run. `own` when some are
        /// those of the start sent here, so that its arrangement fits them.
        case adopt(own: Bool)
        /// Have one terminal join the run.
        case join(String)
        case wait
    }

    enum Answer: Sendable {
        case run(Result<RunStatus, GatewayCallError>)
        case terminals(Result<[TerminalInfo], GatewayCallError>)
        /// To `start` and to `adopt`.
        case started(Result<GatewayRunStarted, GatewayCallError>)
        /// Nil when the server didn't say.
        case mayRepeat(Bool?)
        case joined(Result<RunStatus, GatewayCallError>)
        case waited
    }
}

/// How asking about, starting or adopting a Project ended. Only `running`, `ending`, `watchOnly`,
/// `startedAndEnded`, `interrupted` and `unclear` can follow a start that ran commands.
nonisolated enum ProjectRunOutcome: Sendable, Equatable {
    /// It runs: attach to it.
    case running(ProjectRunning)
    /// Terminals of the Project run without a run, as an older Batty leaves them. Adopt them next.
    case older([TerminalInfo])
    /// Nothing of it runs. `isLost`: it ran until the server restarted.
    case notRunning(isLost: Bool)
    /// The server's Belfry is too old for running Projects.
    case noRuns
    /// The server is ending it now.
    case ending
    /// It runs without a run, and can't get one from here. These terminals, maybe none, can be
    /// shown one by one.
    case watchOnly([TerminalInfo], ProjectRunWatchReason)
    /// The server doesn't let this Mac start terminals.
    case mayNotStart
    case limit(GatewayCallError)
    /// The server refused for another reason of its own.
    case refused(RunRefusal)
    /// It isn't as the last look said, and nothing was started. Look again.
    case startOver
    /// The start worked, and nothing of it runs any more.
    case startedAndEnded(RunStatus?)
    /// The server restarted while it was starting the Project, and nothing of it runs. Some
    /// commands may have run.
    case interrupted
    /// A start was sent, and whether it worked can't be told. Never send another one for it, only
    /// the same one again (`ProjectSentStart`).
    case unclear(GatewayCallError?)
    case helperTooOld
    /// The server says something that this version doesn't know.
    case unknownState
    /// Cancelled before a start was sent.
    case cancelled
    /// No answer, or an error. Nothing was started.
    case failed(GatewayCallError)
}

nonisolated enum ProjectRunWatchReason: Sendable, Equatable {
    /// The server doesn't let this Mac control all of them.
    case notPermitted
    /// A program on the server made at least one with the Project's label, which proves nothing
    /// (`TerminalInfo.placementLabels`). Adopting takes all or none.
    case unprovenTerminals
    /// The saved Project can't be written in Belfry's format, which adopting needs.
    case cannotDescribe(ProjectRunDefinition.Problem)
}

nonisolated struct ProjectRunning: Sendable, Equatable {
    var run: RunStatus
    /// The server's list, for the names (`RunAttachPlan.make`). After a start, the new ones.
    var terminals: [TerminalInfo]
    /// The run has the terminals of the start sent here, so its `origins` fit.
    var startedHere = false
    /// One for each Tab of a start whose answer came. Status 201 without a terminal means that it
    /// was made: a server that restarted no longer has the terminal in its answer.
    var results: [GatewayRunSlotResult] = []
    /// Terminals of the Project that the server didn't let join. They still run.
    var notJoined: [String] = []
}

/// The rules for opening a Project on a server, without sending anything: each answer leads to
/// one next step. They hold that a start is sent only after the server said that nothing runs. When
/// its answer is lost, the same start is sent again if the server knows it by its id
/// (`projects.runs.startOnce`): it then never runs twice. On any other server it is sent a second
/// time at most once, only when no sign of the first can be found there.
nonisolated struct ProjectRunOpenState: Sendable, Equatable {
    /// On each terminal of one start: tells them from every other start's.
    static let startLabel = "batty.start"
    static let mostPolls = 5
    /// Of a start that the server knows by its id.
    static let mostRepeats = 5
    /// How often a look waits for terminals that are being ended. The server signals them and
    /// needs up to four seconds.
    static let mostEndWaits = 6
    /// `ProjectRunOpener` gave up waiting. What it asked for can still go out to the server.
    static let noAnswer = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, message: "no answer in time")

    struct Start: Sendable, Equatable {
        /// The value of `startLabel`.
        var label: String
        /// The slots it makes, which no other start has.
        var slots: Set<String>
        /// An earlier open sent it and got no answer, so the server may answer with what was then.
        var isRepeat = false
        /// It brings back the places of a lost run, so `slots` is empty: every run that comes from
        /// that one has them. Only the label on its terminals tells it from another Mac's.
        var isFromArrangement = false

        /// An adopted run has its slots too, without a terminal.
        func hasTerminals(in run: RunStatus) -> Bool {
            run.slots.contains { slots.contains($0.slot) && $0.terminal != nil }
        }

        /// Whether `running` has terminals of this start. Its list has their labels.
        func isSeen(in running: ProjectRunning) -> Bool {
            guard isFromArrangement else { return hasTerminals(in: running.run) }
            let members = Set(running.run.slots.compactMap(\.terminal))
            return running.terminals.contains { $0.labels[startLabel] == label && members.contains($0.id) }
        }
    }

    private enum Phase: Sendable, Equatable {
        case looking, listing, lookingAgain, waitingForEnd
        case attaching, checkingEnd, joining(String)
        case starting, listingToAdopt, adopting, checkingAdoption(GatewayCallError)
        case checkingStart(GatewayCallError), listingAfterStart(GatewayCallError), waiting(GatewayCallError)
        case checkingBeforeRepeat(GatewayCallError)
        case checkingRepeat(GatewayCallError), waitingToRepeat(GatewayCallError)
        case checkingAnswer(GatewayRunStarted), listingInterrupted
        case finished
    }

    private let projectID: String
    private let start: Start?
    private let isLook: Bool
    private var phase: Phase
    /// The run that the server had, over, when nothing ran.
    private(set) var runBefore: String?
    private var isLost = false
    /// `runBefore`, when the server says that it has ended. What still runs of it is being ended.
    private var endedRun: String?
    private var endWaits = 0
    /// Terminals of a run that has ended still ran after all the waits.
    private(set) var outlastsItsEnd = false
    private(set) var startsSent = 0
    /// A start was sent and its answer didn't come.
    private(set) var isStartOpen = false
    /// The server gave the answer that it keeps for the start's id, so sending it again brings
    /// nothing new.
    private(set) var hasKeptAnswer = false
    private var repeats = 0
    /// The server didn't say whether it knows a start by its id.
    private var mayKnowID = false
    /// The answer to the start, when it was checked before anything was shown.
    private var answer: GatewayRunStarted?
    private var sawOwnTerminal = false
    /// The run that a start from the arrangement made, once an answer or a terminal's label said so.
    private var ownRun: String?
    private var polls = 0
    private var hasCheckedEnd = false
    private var run: RunStatus?
    private var terminals: [TerminalInfo] = []
    private var strays: [String] = []
    private var notJoined: [String] = []

    private init(projectID: String, runBefore: String?, start: Start?, phase: Phase) {
        self.projectID = projectID
        isLook = phase == .looking
        self.runBefore = runBefore
        self.start = start
        self.phase = phase
    }

    /// Asks what runs, and starts nothing.
    static func look(projectID: String) -> (ProjectRunOpenState, ProjectRunOpenStep) {
        (ProjectRunOpenState(projectID: projectID, runBefore: nil, start: nil, phase: .looking), .ask(.run))
    }

    /// Only after a look ended with `.notRunning`; `runBefore` is that look's.
    static func start(projectID: String, runBefore: String?, _ start: Start) -> (ProjectRunOpenState, ProjectRunOpenStep) {
        var state = ProjectRunOpenState(projectID: projectID, runBefore: runBefore, start: start, phase: .starting)
        state.startsSent = 1
        return (state, .ask(.start))
    }

    /// After a look ended with `.older`; `outlastsItsEnd` is that look's.
    static func adopt(projectID: String, outlastsItsEnd: Bool = false) -> (ProjectRunOpenState, ProjectRunOpenStep) {
        var state = ProjectRunOpenState(projectID: projectID, runBefore: nil, start: nil, phase: .listingToAdopt)
        state.outlastsItsEnd = outlastsItsEnd
        return (state, .ask(.terminals))
    }

    mutating func next(_ answer: ProjectRunOpenStep.Answer) -> ProjectRunOpenStep {
        switch (phase, answer) {
        case (.looking, .run(let result)): looked(result, again: false)
        case (.lookingAgain, .run(let result)): looked(result, again: true)
        case (.listing, .terminals(let result)): listed(result)
        case (.waitingForEnd, .waited): ask(.terminals, .listing)
        case (.attaching, .terminals(let result)): attached(result)
        case (.checkingEnd, .run(let result)): checkedEnd(result)
        case (.joining(let id), .joined(let result)): joined(id, result)
        case (.starting, .started(let result)): started(result)
        case (.listingToAdopt, .terminals(let result)): listedToAdopt(result)
        case (.adopting, .started(let result)): adopted(result)
        case (.checkingAdoption(let error), .run(let result)): checkedAdoption(result, after: error)
        case (.checkingStart(let error), .run(let result)): checkedStart(result, after: error)
        case (.checkingBeforeRepeat(let error), .run(let result)): checkedStart(result, after: error, nothingListed: true)
        case (.listingAfterStart(let error), .terminals(let result)): listedAfterStart(result, after: error)
        case (.waiting(let error), .waited): ask(.run, .checkingStart(error))
        case (.checkingRepeat(let error), .mayRepeat(let may)): checkedRepeat(may, after: error)
        case (.waitingToRepeat(let error), .waited): ask(.mayRepeat, .checkingRepeat(error))
        case (.checkingAnswer(let answer), .run(let result)): checkedAnswer(result, answer)
        case (.listingInterrupted, .terminals(let result)): listedInterrupted(result)
        // Not an answer to what was asked.
        default: startsSent > 0 ? done(.unclear(nil)) : done(.unknownState)
        }
    }

    /// The outcome when nothing more is to be sent because the open was cancelled.
    func cancelled() -> ProjectRunOutcome { isStartOpen ? .unclear(nil) : .cancelled }

    private mutating func ask(_ question: ProjectRunOpenStep.Question, _ phase: Phase) -> ProjectRunOpenStep {
        self.phase = phase
        return .ask(question)
    }

    private mutating func done(_ outcome: ProjectRunOutcome) -> ProjectRunOpenStep {
        phase = .finished
        return .done(outcome)
    }

    // MARK: - Looking

    private mutating func looked(_ result: Result<RunStatus, GatewayCallError>, again: Bool) -> ProjectRunOpenStep {
        switch result {
        case .success(let run):
            guard isOurs(run) else { return done(.unknownState) }
            switch run.state {
            case .running: return attach(run)
            case .ending: return done(.ending)
            case .ended, .lost:
                runBefore = run.id
                isLost = run.state == .lost
                endedRun = isLost ? nil : run.id
            case .unknown: return done(.unknownState)
            }
        case .failure(let error) where Self.meansNotFound(error):
            (runBefore, endedRun) = (nil, nil)
            isLost = false
        case .failure(let error):
            return done(error.meansNoRuns ? .noRuns : outcome(error))
        }
        guard again else { return ask(.terminals, .listing) }
        let running = labelled(terminals)
        if running.contains(where: isBeingEnded) {
            if endWaits < Self.mostEndWaits { return waitForEnd() }
            outlastsItsEnd = true
        }
        let proven = running.filter(isProven)
        return done(proven.count == running.count ? .older(proven) : .watchOnly(proven, .unprovenTerminals))
    }

    private mutating func listed(_ result: Result<[TerminalInfo], GatewayCallError>) -> ProjectRunOpenStep {
        switch result {
        case .failure(let error): return done(outcome(error))
        case .success(let list):
            let running = labelled(list)
            guard !running.isEmpty else { return done(.notRunning(isLost: isLost)) }
            terminals = list
            // The run was asked about already, and nothing else runs.
            if (1..<Self.mostEndWaits).contains(endWaits), running.allSatisfy(isBeingEnded) { return waitForEnd() }
            // They may be a start's that finished between the two answers.
            return ask(.run, .lookingAgain)
        }
    }

    private mutating func waitForEnd() -> ProjectRunOpenStep {
        endWaits += 1
        return ask(.wait, .waitingForEnd)
    }

    // MARK: - Attaching

    private mutating func attach(_ run: RunStatus) -> ProjectRunOpenStep {
        self.run = run
        return ask(.terminals, .attaching)
    }

    private mutating func attached(_ result: Result<[TerminalInfo], GatewayCallError>) -> ProjectRunOpenStep {
        switch result {
        case .failure(let error): return done(outcome(error))
        case .success(let list):
            terminals = list
            noteOwnRun(in: list)
            let members = Set(run?.slots.compactMap(\.terminal) ?? [])
            strays = list.filter { terminal in
                // What an earlier run left is being ended.
                terminal.state == .running && !members.contains(terminal.id) && isProven(terminal)
                    && !(run.map { ProjectRuns.isOfAnotherRun(terminal, than: $0.id) } ?? false)
            }.sorted(by: Self.byAge).map(\.id)
            guard hasCheckedEnd || isRunning(run, in: list) else {
                hasCheckedEnd = true
                return ask(.run, .checkingEnd)
            }
            return joinNext()
        }
    }

    /// The run ran, and then none of its terminals did. `isRunning` can be wrong: the list leaves
    /// out a terminal that this version can't read.
    private mutating func checkedEnd(_ result: Result<RunStatus, GatewayCallError>) -> ProjectRunOpenStep {
        if case .success(let run) = result, isOurs(run), run.state == .running {
            guard run.id == self.run?.id else { return attach(run) }
            self.run = run
            return joinNext()
        }
        // The user can start it then.
        if isLook { return looked(result, again: false) }
        switch result {
        case .success(let run) where isOurs(run):
            switch run.state {
            case .ending: return done(.ending)
            case .ended, .lost: return ended(run)
            case .running, .unknown: return done(isStartOpen ? .unclear(nil) : .unknownState)
            }
        case .success: return done(isStartOpen ? .unclear(nil) : .unknownState)
        case .failure(let error) where Self.meansNotFound(error): return ended(run)
        case .failure(let error): return done(outcome(error))
        }
    }

    /// Never starts it again: what ended may have been the start sent here.
    private mutating func ended(_ run: RunStatus?) -> ProjectRunOpenStep {
        if let run, hasOwnTerminals(run) { return done(.startedAndEnded(run)) }
        if let answer { return answeredAndEnded(answer, now: run) }
        return done(isStartOpen ? .unclear(nil) : .startOver)
    }

    /// One at a time, so that one the server refuses keeps no other out.
    private mutating func joinNext() -> ProjectRunOpenStep {
        guard let run else { return done(.unknownState) }
        guard !strays.isEmpty else {
            return done(.running(ProjectRunning(run: run, terminals: terminals, startedHere: hasOwnTerminals(run),
                                                results: answer.flatMap { $0.run.id == run.id ? $0.results : nil } ?? [], notJoined: notJoined)))
        }
        let id = strays.removeFirst()
        return ask(.join(id), .joining(id))
    }

    private mutating func joined(_ id: String, _ result: Result<RunStatus, GatewayCallError>) -> ProjectRunOpenStep {
        switch result {
        case .success(let run) where run.id == self.run?.id: self.run = run
        // On its way out, so it isn't one that stays outside. The others go on joining.
        case .failure(.runRefused(let refusal)) where refusal.saysNotRunning(terminal: id): break
        case .failure(.runRefused): notJoined.append(id)
        case .success, .failure:
            notJoined += [id] + strays
            strays = []
        }
        return joinNext()
    }

    // MARK: - Starting

    private mutating func started(_ result: Result<GatewayRunStarted, GatewayCallError>) -> ProjectRunOpenStep {
        switch result {
        case .success(let answer):
            hasKeptAnswer = true
            guard isOurs(answer.run) else { return done(.unclear(nil)) }
            if answer.started, start?.isFromArrangement == true { ownRun = answer.run.id.lowercased() }
            if isKnownByID || mayKnowID {
                // It can say what was then.
                isStartOpen = true
                self.answer = answer
                return ask(.run, .checkingAnswer(answer))
            }
            guard answer.started else { return attachToLive(answer.run) }
            return done(.running(ProjectRunning(run: answer.run, terminals: answer.results.compactMap(\.terminal), startedHere: true, results: answer.results)))
        case .failure(let error) where error.leavesOutcomeOpen || (repeats > 0 && Self.meansNoAnswer(error)):
            let isFirst = !isStartOpen
            isStartOpen = true
            guard isFirst || repeats > 0 else { return done(.unclear(error)) }
            if case .runRefused = error {
                // An answer, and the server keeps it. Its terminals can run.
                hasKeptAnswer = true
                return ask(.run, .checkingStart(error))
            }
            if isFirst { return ask(.mayRepeat, .checkingRepeat(error)) }
            return repeats < Self.mostRepeats ? ask(.wait, .waitingToRepeat(error)) : ask(.run, .checkingStart(error))
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.interrupted:
            hasKeptAnswer = true
            isStartOpen = true
            // After an update of the server its terminals still run.
            return ask(.terminals, .listingInterrupted)
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.running:
            return ask(.terminals, .listingToAdopt)
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.notLost && isStartOpen:
            // Somebody was faster, and that can be the first copy. Its end is known, unlike this answer's.
            return ask(.run, .checkingStart(Self.noAnswer))
        case .failure(let error) where Self.meansNotPermitted(error) && !isStartOpen:
            return done(.mayNotStart)
        case .failure(let error):
            return done(outcome(error))
        }
    }

    /// The server started nothing, because of `run`.
    private mutating func attachToLive(_ run: RunStatus) -> ProjectRunOpenStep {
        switch run.state {
        case .running: attach(run)
        case .ending: done(.ending)
        case .ended, .lost, .unknown: done(isStartOpen ? .unclear(nil) : .unknownState)
        }
    }

    // MARK: - After a start whose answer didn't come

    /// Whether the server keeps its answer for the start's id.
    private var isKnownByID: Bool { repeats > 0 || start?.isRepeat == true }

    private mutating func checkedRepeat(_ may: Bool?, after error: GatewayCallError) -> ProjectRunOpenStep {
        if may == nil { mayKnowID = true }
        guard may == true else { return ask(.run, .checkingStart(error)) }
        repeats += 1
        startsSent += 1
        return ask(.start, .starting)
    }

    private mutating func checkedAnswer(_ result: Result<RunStatus, GatewayCallError>, _ answer: GatewayRunStarted) -> ProjectRunOpenStep {
        switch result {
        case .success(let run):
            guard isOurs(run) else { return done(.unclear(nil)) }
            switch run.state {
            case .running: return attach(run)
            case .ending: return done(.ending)
            case .ended, .lost: return answeredAndEnded(answer, now: run)
            case .unknown: return done(.unclear(nil))
            }
        case .failure(let error): return Self.meansNotFound(error) ? answeredAndEnded(answer, now: nil) : done(.unclear(error))
        }
    }

    private mutating func answeredAndEnded(_ answer: GatewayRunStarted, now run: RunStatus?) -> ProjectRunOpenStep {
        // Nothing was started for it, because of a run that is over now.
        guard answer.started else { return done(.startOver) }
        return done(.startedAndEnded(run.flatMap { $0.id == answer.run.id ? $0 : nil } ?? answer.run))
    }

    private mutating func listedInterrupted(_ result: Result<[TerminalInfo], GatewayCallError>) -> ProjectRunOpenStep {
        // Without a list `listedToAdopt` says that it isn't clear.
        if case .success(let list) = result, labelled(list).isEmpty { return done(.interrupted) }
        return listedToAdopt(result)
    }

    private mutating func checkedStart(_ result: Result<RunStatus, GatewayCallError>, after error: GatewayCallError, nothingListed: Bool = false) -> ProjectRunOpenStep {
        switch result {
        case .success(let run):
            guard isOurs(run) else { return done(.unclear(error)) }
            switch run.state {
            case .running: return attach(run)
            case .ending: return done(.ending)
            case .ended, .lost:
                if hasOwnTerminals(run) { return done(.startedAndEnded(run)) }
                if run.id == runBefore { break }
                // Whose it is, only its terminals say.
                if start?.isFromArrangement == true, !nothingListed { break }
                return done(.unclear(error))
            case .unknown: return done(.unclear(error))
            }
        case .failure(let failure):
            guard Self.meansNotFound(failure) else { return done(.unclear(error)) }
        }
        if nothingListed {
            startsSent += 1
            return ask(.start, .starting)
        }
        // Not proof that it didn't start: a run is stored only once all its terminals are made.
        return ask(.terminals, .listingAfterStart(error))
    }

    private mutating func listedAfterStart(_ result: Result<[TerminalInfo], GatewayCallError>, after error: GatewayCallError) -> ProjectRunOpenStep {
        guard case .success(let list) = result else { return done(.unclear(error)) }
        noteOwnRun(in: list)
        let own = list.filter(isOwn)
        if !own.isEmpty { sawOwnTerminal = true }
        if sawOwnTerminal {
            if polls < Self.mostPolls {
                polls += 1
                return ask(.wait, .waiting(error))
            }
            // The server couldn't store its run.
            return own.contains(where: Self.mayRun) ? listedToAdopt(result) : done(.startedAndEnded(nil))
        }
        if !labelled(list).isEmpty { return listedToAdopt(result) }
        // It answered, so it isn't starting anything any more, and it has nothing of ours.
        if case .runRefused(let refusal) = error, !isKnownByID { return done(.refused(refusal)) }
        guard startsSent == 1, error != Self.noAnswer, !isKnownByID else { return done(.unclear(error)) }
        // It can have started, and its terminals be gone again, since the last answer about the run.
        return ask(.run, .checkingBeforeRepeat(error))
    }

    // MARK: - Adopting

    private mutating func listedToAdopt(_ result: Result<[TerminalInfo], GatewayCallError>) -> ProjectRunOpenStep {
        // An adoption needs a definition, which a start from the arrangement doesn't have.
        if start?.isFromArrangement == true {
            if case .failure(let error) = result { return done(outcome(error)) }
            return done(isStartOpen ? .unclear(nil) : .startOver)
        }
        switch result {
        case .failure(let error): return done(outcome(error))
        case .success(let list):
            terminals = list
            let running = labelled(list)
            guard running.allSatisfy(isProven) else { return done(.watchOnly(running.filter(isProven), .unprovenTerminals)) }
            // Also when none is listed: the server may know some that this Mac may not see, and it
            // starts nothing for an adoption.
            let own = running.contains(where: isOwn)
            if own { sawOwnTerminal = true }
            return ask(.adopt(own: own), .adopting)
        }
    }

    private mutating func adopted(_ result: Result<GatewayRunStarted, GatewayCallError>) -> ProjectRunOpenStep {
        switch result {
        case .success(let answer):
            guard isOurs(answer.run) else { return done(isStartOpen ? .unclear(nil) : .unknownState) }
            guard answer.started else { return attachToLive(answer.run) }
            return done(.running(ProjectRunning(run: answer.run, terminals: terminals, startedHere: hasOwnTerminals(answer.run))))
        case .failure(let error) where error.leavesOutcomeOpen:
            return ask(.run, .checkingAdoption(error))
        case .failure(let error) where Self.meansNotPermitted(error):
            return done(.watchOnly(labelled(terminals).filter(isProven), .notPermitted))
        case .failure(.runRefused(let refusal)) where Self.meansNothingToAdopt(refusal) && sawOwnTerminal:
            return done(.startedAndEnded(nil))
        // The server lists them as running and takes none of them: it is still ending them.
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.nothingToAdopt && outlastsItsEnd && !isStartOpen && !labelled(terminals).isEmpty:
            return done(.ending)
        case .failure(let error):
            return done(outcome(error))
        }
    }

    private mutating func checkedAdoption(_ result: Result<RunStatus, GatewayCallError>, after error: GatewayCallError) -> ProjectRunOpenStep {
        guard case .success(let run) = result, isOurs(run), run.state.isLive else { return done(isStartOpen ? .unclear(error) : .failed(error)) }
        return attachToLive(run)
    }

    // MARK: - Reading answers

    /// For an error that starts nothing. Once a start's answer is missing, no other call's error
    /// says anything about it.
    private func outcome(_ error: GatewayCallError) -> ProjectRunOutcome {
        if isStartOpen { return .unclear(error) }
        switch error {
        case .helperTooOld: return .helperTooOld
        case .belfry(.limit): return .limit(error)
        case .runRefused(let refusal):
            switch (refusal.code, refusal.reason) {
            case (BelfryErrorCode.limitReached, _), (BelfryErrorCode.rateLimited, _), (BelfryErrorCode.atCapacity, _): return .limit(error)
            case (_, RunRefusal.Reason.changed), (_, RunRefusal.Reason.running), (_, RunRefusal.Reason.notLost): return .startOver
            case _ where Self.meansNothingToAdopt(refusal): return .startOver
            default: return .refused(refusal)
            }
        default: return .failed(error)
        }
    }

    /// To an adoption. `commands` is what a server says that doesn't know `adoptOnly`.
    private static func meansNothingToAdopt(_ refusal: RunRefusal) -> Bool {
        refusal.reason == RunRefusal.Reason.nothingToAdopt || refusal.reason == RunRefusal.Reason.commands
    }

    /// Also when nothing was sent: the start before it was.
    static func meansNoAnswer(_ error: GatewayCallError) -> Bool {
        switch error {
        case .transport, .gatewayUnavailable: true
        default: false
        }
    }

    static func meansNotFound(_ error: GatewayCallError) -> Bool {
        if case .runRefused(let refusal) = error { refusal.code == BelfryErrorCode.notFound } else { false }
    }

    static func meansNotPermitted(_ error: GatewayCallError) -> Bool {
        if case .runRefused(let refusal) = error { refusal.code == BelfryErrorCode.notPermitted } else { false }
    }

    private func isOurs(_ run: RunStatus) -> Bool {
        ProjectRuns.normalizedID(run.projectId) == projectID
    }

    /// Whether the run has a terminal of the start sent here.
    private func hasOwnTerminals(_ run: RunStatus) -> Bool {
        guard let start else { return false }
        return start.isFromArrangement ? ownRun != nil && run.id.lowercased() == ownRun : start.hasTerminals(in: run)
    }

    private mutating func noteOwnRun(in list: [TerminalInfo]) {
        guard start?.isFromArrangement == true, let run = list.first(where: isOwn)?.labels[ProjectRuns.runLabel] else { return }
        ownRun = run.lowercased()
    }

    /// Whether a terminal of the run was running when the list was made. This Mac may not see all.
    private func isRunning(_ run: RunStatus?, in list: [TerminalInfo]) -> Bool {
        let running = Set(list.filter(Self.mayRun).map(\.id))
        return run?.slots.contains { $0.state == .running && ($0.terminal.map(running.contains) ?? true) } ?? false
    }

    /// Every terminal that keeps the server from starting the Project, or that might: a state
    /// this version doesn't know counts as running.
    private func labelled(_ terminals: [TerminalInfo]) -> [TerminalInfo] {
        terminals.filter { terminal in
            Self.mayRun(terminal) && (ProjectRuns.isLabelled(terminal.labels, for: projectID)
                || (runBefore != nil && terminal.labels[ProjectRuns.runLabel] == runBefore))
        }.sorted(by: Self.byAge)
    }

    /// Whether it carries the label of the run that has ended. An adoption writes the new run's
    /// label, and an older Batty's terminals have none.
    private func isBeingEnded(_ terminal: TerminalInfo) -> Bool {
        endedRun != nil && terminal.labels[ProjectRuns.runLabel]?.lowercased() == endedRun?.lowercased()
    }

    /// Whether the start sent here made it.
    private func isOwn(_ terminal: TerminalInfo) -> Bool {
        start.map { terminal.labels[Self.startLabel] == $0.label } ?? false
    }

    private func isProven(_ terminal: TerminalInfo) -> Bool {
        ProjectRuns.isLabelled(terminal.placementLabels, for: projectID)
    }

    private static func mayRun(_ terminal: TerminalInfo) -> Bool {
        if case .exited = terminal.state { false } else { true }
    }

    private static func byAge(_ a: TerminalInfo, _ b: TerminalInfo) -> Bool {
        (a.createdAt, a.id) < (b.createdAt, b.id)
    }
}

extension ProjectRuns {
    /// Whether `terminal` was put into another run than `runID`. While `runID` runs, that one is
    /// over, and the terminal is on its way out.
    nonisolated static func isOfAnotherRun(_ terminal: TerminalInfo, than runID: String) -> Bool {
        terminal.labels[runLabel].map { $0.lowercased() != runID.lowercased() } ?? false
    }
}

extension RunRefusal {
    /// To a join: this terminal has ended or, with Belfry 0.4.3 or later, is being ended. Without
    /// its id the refusal is about the run.
    nonisolated func saysNotRunning(terminal id: String) -> Bool {
        reason == Reason.notRunning && terminals?.contains { $0.lowercased() == id.lowercased() } == true
    }
}
