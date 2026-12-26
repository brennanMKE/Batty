// ProjectRunEndStep.swift

import BelfryProtocol
import Foundation
import GatewayProtocol

/// What to do next about a running Project that the user wants to end.
nonisolated enum ProjectRunEndStep: Sendable, Equatable {
    case ask(Question)
    case done(ProjectRunEndOutcome)

    enum Question: Sendable, Equatable {
        /// What runs, and what this Mac may do about it. Ends nothing.
        case look
        /// Ask the user about the last look.
        case confirm(ProjectEndReason)
        /// Read the run once more, right before the End.
        case check
        /// Send the End, once, for this run.
        case end(run: String, revision: UInt64)
        /// Read what became of an End that got no answer.
        case read
        case wait
    }

    enum Answer: Sendable {
        /// The summary goes with `.running`; nil when the server didn't say what this Mac may do.
        case looked(ProjectRunOutcome, ProjectEndSummary?)
        case confirmed(Bool)
        case run(Result<RunStatus, GatewayCallError>)
        case ended(Result<RunEndResponse, GatewayCallError>)
        case waited
    }
}

/// What the server was told to end. It says so before the programs are gone.
nonisolated struct ProjectRunEnded: Sendable, Equatable {
    var runID: String
    /// Terminal id → its name.
    var terminals: [String: String]
}

nonisolated enum ProjectRunEndOutcome: Sendable, Equatable {
    struct Remaining: Sendable, Equatable {
        /// Those that run. This Mac may not see all, and knows no name of those.
        var count: Int
        var names: [String]
        /// The server doesn't let this Mac end any of them.
        var mayNotEnd: Bool
        /// Of those with a name, in the same order.
        var terminals: [String] = []
    }

    case ended(ProjectRunEnded)
    case partly(ProjectRunEnded, Remaining)
    /// Nothing of it runs, and no End was sent.
    case notRunning
    /// Its terminals run without a run, which is what an End is for.
    case withoutRun
    /// The server lets this Mac end none of them.
    case mayNotEnd
    /// Somebody else is ending it.
    case ending
    /// An End was sent, and what became of it can't be told.
    case unclear
    case cancelled
    /// The look, or the End, failed, and nothing was ended.
    case failed(ProjectRunOutcome)
}

/// The rules for ending a Project on a server, without sending anything: each answer leads to one
/// next step. They hold that an End is sent once for each time the user confirms, only for the
/// very run and members that were shown, and that "ended" is said only on the server's word.
nonisolated struct ProjectRunEndState: Sendable, Equatable {
    /// Of a run whose End got no answer.
    static let mostReads = 10
    /// The server signals each terminal and needs up to four seconds until it is gone. So a run
    /// that still runs may be one where the End did what it could.
    static let readsWhileSomeStay = 5
    static let mostChecks = 3

    private enum Phase: Sendable, Equatable {
        case looking(ProjectEndReason), confirming, checking, ending, reading, waiting, finished
    }

    private var phase = Phase.looking(.asked)
    /// The last look at a run that can be ended: what the user is asked about.
    private(set) var shown: ProjectEndSummary?
    /// What the user confirmed. Gone once an End was sent for it.
    private(set) var confirmed: ProjectEndSummary?
    /// What the last End was sent for.
    private var sent: ProjectEndSummary?
    /// An End was sent whose answer never came. A later one's answer doesn't change that.
    private(set) var isUnanswered = false
    private(set) var endsSent = 0
    private var reads = 0
    private var checks = 0

    static func begin() -> (ProjectRunEndState, ProjectRunEndStep) { (ProjectRunEndState(), .ask(.look)) }

    private init() {}

    /// An End is on its way, or its answer is missing.
    var mayHaveEnded: Bool { isUnanswered || phase == .ending }

    /// The outcome is known.
    var isFinished: Bool { phase == .finished }

    /// The outcome when nothing more is to be sent.
    var stopped: ProjectRunEndOutcome { mayHaveEnded ? .unclear : .cancelled }

    mutating func next(_ answer: ProjectRunEndStep.Answer) -> ProjectRunEndStep {
        switch (phase, answer) {
        case (.looking(let reason), .looked(let outcome, let summary)): looked(outcome, summary, reason)
        case (.confirming, .confirmed(let yes)): confirmed(yes)
        case (.checking, .run(let result)): checked(result)
        case (.ending, .ended(let result)): ended(result)
        case (.reading, .run(let result)): read(result)
        case (.waiting, .waited): ask(.read, .reading)
        // Not an answer to what was asked.
        default: done(stopped)
        }
    }

    private mutating func ask(_ question: ProjectRunEndStep.Question, _ phase: Phase) -> ProjectRunEndStep {
        self.phase = phase
        return .ask(question)
    }

    private mutating func done(_ outcome: ProjectRunEndOutcome) -> ProjectRunEndStep {
        phase = .finished
        return .done(outcome)
    }

    /// `outcome` says that nothing was ended, which nobody knows after an End without an answer.
    private mutating func nothingEnded(_ outcome: ProjectRunEndOutcome) -> ProjectRunEndStep { done(isUnanswered ? .unclear : outcome) }

    // MARK: - Before the End

    private mutating func looked(_ outcome: ProjectRunOutcome, _ summary: ProjectEndSummary?, _ reason: ProjectEndReason) -> ProjectRunEndStep {
        switch outcome {
        case .running:
            guard let summary else { return nothingEnded(.failed(.failed(ProjectRunOpenState.noAnswer))) }
            if isUnanswered, let sent, summary.runID != sent.runID { return done(.ended(Self.all(of: sent))) }
            // Its last ones ended between the two answers.
            if summary.rows.isEmpty, summary.staying.isEmpty, summary.hidden == 0 {
                guard isUnanswered, let sent else { return done(.notRunning) }
                return done(.ended(Self.all(of: sent)))
            }
            guard !summary.rows.isEmpty else {
                guard isUnanswered, let sent else { return done(.mayNotEnd) }
                var ended = Self.all(of: sent)
                for staying in summary.staying { ended.terminals[staying.terminal] = nil }
                return done(.partly(ended, Self.remaining(summary)))
            }
            if let confirmed, Self.isCovered(summary, by: confirmed) { return ask(.check, .checking) }
            confirmed = nil
            shown = summary
            return ask(.confirm(reason), .confirming)
        case .notRunning, .older, .watchOnly:
            // Terminals that are being ended run for a moment without their run.
            if isUnanswered, let sent { return done(.ended(Self.all(of: sent))) }
            return done(outcome.isNotRunning ? .notRunning : .withoutRun)
        case .noRuns: return nothingEnded(.withoutRun)
        case .ending: return isUnanswered ? wait() : done(.ending)
        case .cancelled: return done(stopped)
        case .mayNotStart: return nothingEnded(.mayNotEnd)
        default: return nothingEnded(.failed(outcome))
        }
    }

    /// Whether an End of what `now` shows ends nothing that `confirmed` didn't show. The revision
    /// says that nobody joined or left; an End also takes what only has the run's label. The
    /// question can be up for long: an agent, or another client in control, that it didn't name
    /// for a terminal is asked about too.
    static func isCovered(_ now: ProjectEndSummary, by confirmed: ProjectEndSummary) -> Bool {
        guard now.runID == confirmed.runID, now.revision == confirmed.revision else { return false }
        return now.rows.allSatisfy { row in
            guard let shown = confirmed.rows.first(where: { $0.id == row.id }) else { return false }
            return (shown.isAgent || !row.isAgent) && (row.controller == nil || row.controller == shown.controller)
        }
    }

    /// Terminals of the Project that aren't in the run that was ended, and still run. The question named them.
    var besideTheRun: [ProjectEndSummary.Staying] { sent?.staying.filter { $0.slot == nil } ?? [] }

    /// What the last End was for: some may be on their way out.
    var sentFor: Set<String> { sent?.ids ?? [] }

    private mutating func confirmed(_ yes: Bool) -> ProjectRunEndStep {
        guard yes, let shown else { return done(.cancelled) }
        confirmed = shown
        checks = 0
        return ask(.look, .looking(.changed))
    }

    private mutating func checked(_ result: Result<RunStatus, GatewayCallError>) -> ProjectRunEndStep {
        guard let confirmed else { return done(stopped) }
        switch result {
        case .success(let run) where run.state == .running && run.id == confirmed.runID && run.membersRevision == confirmed.revision:
            (sent, self.confirmed) = (confirmed, nil)
            endsSent += 1
            return ask(.end(run: confirmed.runID, revision: confirmed.revision), .ending)
        case .success, .failure(.runRefused):
            checks += 1
            guard checks < Self.mostChecks else { return nothingEnded(.failed(.startOver)) }
            return ask(.look, .looking(.changed))
        case .failure(let error): return nothingEnded(.failed(.failed(error)))
        }
    }

    // MARK: - After it

    private mutating func ended(_ result: Result<RunEndResponse, GatewayCallError>) -> ProjectRunEndStep {
        guard let sent else { return done(.unclear) }
        switch result {
        case .success(let response):
            guard response.remaining.isEmpty else { return done(.partly(Self.told(sent, response), Self.remaining(response, of: sent))) }
            guard response.state == .ended else { return lost() }
            return done(.ended(Self.told(sent, response)))
        case .failure(let error) where error.leavesOutcomeOpen: return lost()
        case .failure(let error) where ProjectRunOpenState.meansNotPermitted(error): return nothingEnded(.mayNotEnd)
        // The Project's run is another one. This End did nothing, but the one before it, which got
        // no answer, was for the same run, and that is over.
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.otherRun && isUnanswered:
            return done(.ended(Self.all(of: sent)))
        // Another run or revision, or no run, by now. Nothing was ended.
        case .failure(.runRefused), .failure(.belfry(.http(status: 404, _))): return ask(.look, .looking(.changed))
        case .failure(let error): return nothingEnded(.failed(.failed(error)))
        }
    }

    private mutating func lost() -> ProjectRunEndStep {
        isUnanswered = true
        reads = 0
        return ask(.read, .reading)
    }

    private mutating func wait() -> ProjectRunEndStep {
        reads < Self.mostReads ? ask(.wait, .waiting) : done(.unclear)
    }

    private mutating func read(_ result: Result<RunStatus, GatewayCallError>) -> ProjectRunEndStep {
        guard let sent else { return done(.unclear) }
        reads += 1
        switch result {
        case .success(let run) where run.id != sent.runID: return done(.ended(Self.all(of: sent)))
        case .success(let run):
            switch run.state {
            case .ended, .lost: return done(.ended(Self.all(of: sent)))
            case .ending, .unknown: return wait()
            case .running:
                let running = Set(run.slots.filter { $0.state == .running }.compactMap(\.terminal))
                let left = sent.ids.intersection(running)
                if left != sent.ids || !sent.staying.isEmpty || sent.hidden > 0, !left.isEmpty, reads < Self.readsWhileSomeStay { return wait() }
                return ask(.look, .looking(.unanswered))
            }
        case .failure(let error) where ProjectRunOpenState.meansNotFound(error): return done(.ended(Self.all(of: sent)))
        case .failure: return wait()
        }
    }

    // MARK: - What to say of it

    private static func all(of sent: ProjectEndSummary) -> ProjectRunEnded {
        ProjectRunEnded(runID: sent.runID, terminals: Dictionary(sent.rows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The answer names the members only, and not the others with the run's label.
    private static func told(_ sent: ProjectEndSummary, _ response: RunEndResponse) -> ProjectRunEnded {
        // It was over by then: another Mac ended it a moment before, and they may still be going.
        guard !response.results.isEmpty else { return all(of: sent) }
        let told = Set(response.results.filter { $0.outcome == RunEndResult.ended }.compactMap(\.terminal))
        var ended = all(of: sent)
        let strays = Set(sent.rows.filter { $0.slot == nil }.map(\.id))
        ended.terminals = ended.terminals.filter { told.contains($0.key) || strays.contains($0.key) }
        for id in told where ended.terminals[id] == nil {
            ended.terminals[id] = sent.staying.first { $0.terminal == id }?.name ?? ProjectEndSummary.unnamed((response.results.firstIndex { $0.terminal == id } ?? 0) + 1)
        }
        return ended
    }

    private static func remaining(_ now: ProjectEndSummary) -> ProjectRunEndOutcome.Remaining {
        .init(count: now.staying.count + now.hidden, names: now.staying.map(\.name), mayNotEnd: true, terminals: now.staying.map(\.terminal))
    }

    private static func remaining(_ response: RunEndResponse, of sent: ProjectEndSummary) -> ProjectRunEndOutcome.Remaining {
        let known = Dictionary((sent.rows.map { ($0.slot, $0.id, $0.name) } + sent.staying.map { ($0.slot, $0.terminal, $0.name) }).compactMap { slot, id, name in slot.map { ($0, (id: id, name: name)) } },
                               uniquingKeysWith: { first, _ in first })
        let left = response.remaining.compactMap { known[$0] }
        let refusals = response.results.filter { response.remaining.contains($0.slot) }.map { $0.error?.code }
        return .init(count: response.remaining.count, names: left.map(\.name),
                     mayNotEnd: refusals.allSatisfy { $0 == BelfryErrorCode.notPermitted || $0 == BelfryErrorCode.notFound }, terminals: left.map(\.id))
    }
}

private extension ProjectRunOutcome {
    nonisolated var isNotRunning: Bool { if case .notRunning = self { true } else { false } }
}
