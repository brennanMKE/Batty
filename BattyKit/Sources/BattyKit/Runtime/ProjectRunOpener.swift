// ProjectRunOpener.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectRunOpener")

/// Asks a server about one Project and starts it there: `look` first, then what its outcome says.
/// It sends what `ProjectRunOpenState` decides, and ends no terminal. One for each open.
final class ProjectRunOpener {
    /// For a question.
    static let answerLimit: Duration = .seconds(10)
    /// The gateway gives up on a start after about a minute and a half. This is for a helper that hangs.
    static let startLimit: Duration = .seconds(120)
    static let pollInterval: Duration = .seconds(1)
    /// For all copies of one start together, from the first one on, so that a helper that hangs at
    /// each copy keeps the user a minute longer than one that hangs at a single one.
    static let repeatLimit: Duration = .seconds(180)

    let projectID: String
    let server: RemoteServerRef
    let calls: any GatewayCalling
    let clientName: String
    let clock: any SchedulingClock
    private let newLabel: () -> String
    /// A start got no clear answer, so terminals of ours may run on the server (its pin).
    private let onUnclear: (String) -> Void
    private let sentStarts: ProjectSentStarts
    private let key: ProjectRunKey
    /// The start that `start` sends. After an open that got no answer it is that one's, not the
    /// one that `start` was given.
    private(set) var sent: ProjectSentStart?
    /// The start's outcome is that it ended, and it had when this open began: the open started nothing.
    private(set) var hadEnded = false
    /// The run that the last look found, when the server lost it. It has the commands that
    /// `startAgain` runs.
    private(set) var lostRun: RunStatus?
    /// The last look found nothing that runs, and the server takes commands with tab characters and
    /// long ones: it pastes them, or leaves them untyped and says so.
    private(set) var pastesCommands = false
    /// Whether the server was sure to know the start by its id when this open first sent it. A
    /// helper or server that was replaced since then can't have learned it.
    private var knewStarts: Bool?
    /// Of this opener's one start or restart.
    var firstSentAt: Duration?
    /// Asked right before each question and each copy. Once it says no, nothing more is sent, as
    /// after a cancel.
    var isWanted: () -> Bool = { true }
    /// What the last look allows, once.
    private var allowed: Allowed?
    private var lastRun: RunStatus?
    private var lastList: [TerminalInfo] = []

    private enum Allowed {
        case start(runBefore: String?)
        case adopt([TerminalInfo], outlastsItsEnd: Bool)
    }

    init(projectID: UUID, server: RemoteServerRef, calls: any GatewayCalling, clientName: String = BelfryTerminalTags.currentClientName,
         clock: any SchedulingClock = SystemClock(), newLabel: @escaping () -> String = { UUID().uuidString.lowercased() },
         sentStarts: ProjectSentStarts = ProjectSentStarts(), onUnclear: @escaping (String) -> Void) {
        self.projectID = projectID.uuidString.lowercased()
        self.server = server
        self.calls = calls
        self.clientName = clientName
        self.clock = clock
        self.newLabel = newLabel
        self.onUnclear = onUnclear
        self.sentStarts = sentStarts
        key = ProjectRunKey(projectID: projectID, pin: server.pin)
    }

    /// Whether the Project runs on the server. Starts nothing. While an End of it, this Mac's or
    /// another one's, is still going, it waits a few seconds for that.
    ///
    /// A Start Again that got no answer can have run and ended. With `beforeStart` the outcome says
    /// so once (`hadEnded`), or the user would start it a second time without knowing.
    func look(beforeStart: Bool = false) async -> ProjectRunOutcome {
        (allowed, lostRun, lastRun, lastList) = (nil, nil, nil, [])
        pastesCommands = false
        let (state, outcome) = await run(ProjectRunOpenState.look(projectID: projectID), start: nil, adoption: nil)
        switch outcome {
        case .notRunning(let isLost):
            if beforeStart, noteEndedStartAgain() {
                hadEnded = true
                return .startedAndEnded(nil)
            }
            if isLost, let run = lastRun, run.id == state.runBefore { lostRun = run }
            allowed = .start(runBefore: state.runBefore)
            pastesCommands = await pastesNow()
        case .older(let terminals): allowed = .adopt(terminals, outlastsItsEnd: state.outlastsItsEnd)
        default: break
        }
        return outcome
    }

    /// Starts the Project with the commands in `definition`, which the user approved. `project` is
    /// the one that `definition` was made from. Without a look right before that ended with
    /// `.notRunning`, it sends nothing, and also not when a command needs a paste and the server
    /// doesn't paste any more. If an earlier open sent the same start and got no answer,
    /// that one is sent again, so that the two can't both run.
    func start(_ definition: ProjectRunDefinition, of project: Project, grid: TerminalGrid? = nil) async -> ProjectRunOutcome {
        guard definition.project.id == projectID else { return .startOver }
        return await send(newStart(definition, of: project, grid: grid))
    }

    /// Brings back all places of `lostRun`, with the names and commands that the server keeps.
    /// Without a definition, since a new one has new places, and no kept place would get its
    /// command. `runsCommands`: the user approved them, as `lostRun` has them. Otherwise as `start`.
    func startAgain(named name: String, runsCommands: Bool, grid: TerminalGrid? = nil) async -> ProjectRunOutcome {
        guard let run = lostRun, case .start(let runBefore) = allowed, run.id == runBefore else { return .startOver }
        return await send(newStart(from: run, named: name, runsCommands: runsCommands, grid: grid))
    }

    private func send(_ new: ProjectSentStart) async -> ProjectRunOutcome {
        guard case .start(let runBefore) = allowed else { return .startOver }
        allowed = nil
        // The server or the helper can be an older one by now.
        if new.needsPaste { guard await pastesNow() else { return .startOver } }
        knewStarts = await knowsStarts()
        var sent = new
        if knewStarts != false, let unanswered = sentStarts[key, at: .init(clock)], unanswered.asksFor(new.source) {
            // Also when the server doesn't say now: no server does more for an old id than for a new one.
            sent = unanswered
            sent.start.isRepeat = true
        }
        self.sent = sent
        let begin = ProjectRunOpenState.start(projectID: projectID, runBefore: runBefore, sent.start)
        let (state, outcome) = await run(begin, start: sent.request, adoption: sent.definition.map(Self.adoptionRequest))
        if Self.isKnown(state, outcome, sent.start) { sentStarts.forget(sent, for: key) }
        if case .startedAndEnded(let run?) = outcome { hadEnded = run.id == runBefore }
        return outcome
    }

    /// Whether the server still lists a terminal of a Start Again without an answer, now that
    /// nothing runs: it ran, and nobody knew that.
    private func noteEndedStartAgain() -> Bool {
        guard let kept = sentStarts[key, at: .init(clock)], case .lostRun = kept.source,
              lastList.contains(where: { $0.labels[ProjectRunOpenState.startLabel] == kept.start.label }) else { return false }
        sentStarts.forget(kept, for: key)
        return true
    }

    /// Whether nothing of the start can come any more that isn't known now. A refusal of a repeat
    /// says nothing of the first one, which can still be on its way.
    nonisolated static func isKnown(_ state: ProjectRunOpenState, _ outcome: ProjectRunOutcome, _ start: ProjectRunOpenState.Start) -> Bool {
        if state.hasKeptAnswer { return true }
        switch outcome {
        case .running(let running): if running.startedHere { return true }
        case .startedAndEnded: return true
        default: break
        }
        return !state.isStartOpen && !start.isRepeat
    }

    /// Has the server take the Project's running terminals into a run. Starts nothing, also when
    /// they have ended by then. Only after a look that ended with `.older`.
    func adopt(_ project: Project) async -> ProjectRunOutcome {
        guard case .adopt(let terminals, let outlastsItsEnd) = allowed, project.id.uuidString.lowercased() == projectID else { return .startOver }
        allowed = nil
        do throws(ProjectRunDefinition.Problem) {
            let definition = try Self.definitionForAdopting(project)
            return await run(ProjectRunOpenState.adopt(projectID: projectID, outlastsItsEnd: outlastsItsEnd), start: nil, adoption: Self.adoptionRequest(definition)).1
        } catch {
            return .watchOnly(terminals, .cannotDescribe(error))
        }
    }

    // MARK: - Requests

    private func newStart(_ definition: ProjectRunDefinition, of project: Project, grid: TerminalGrid?) -> ProjectSentStart {
        let label = newLabel()
        return ProjectSentStart(
            request: startRequest(definition, of: project, label: label, grid: grid), source: .project(definition, project.layout),
            start: .init(label: label, slots: Set(definition.project.tabs.map(\.id))), sentAt: .init(clock))
    }

    /// An older server ignores the `requestID`, and an older helper drops it.
    private func startRequest(_ definition: ProjectRunDefinition, of project: Project, label: String, grid: TerminalGrid?) -> RunStartRequest {
        // The labels that an older Batty finds a Project's terminals by. Nothing here reads the place.
        let places = definition.origins.map { ($0.slot, [ProjectSlotRequest.slotLabel: "\($0.pane).\($0.tab)"]) }
        return RunStartRequest(
            definition: definition.definition, commandsHash: definition.commandsHash, client: clientName,
            columns: grid.map { Int($0.columns) }, rows: grid.map { Int($0.rows) },
            labels: [ProjectSlotRequest.projectLabel: projectID, ProjectRunOpenState.startLabel: label],
            slotLabels: Dictionary(places, uniquingKeysWith: { first, _ in first }),
            tags: BelfryTerminalTags.project(named: project.name),
            arrangement: RunArrangement.initial(for: definition, layout: project.layout).encodedForStart(),
            requestID: UUID().uuidString.lowercased())
    }

    private func newStart(from run: RunStatus, named name: String, runsCommands: Bool, grid: TerminalGrid?) -> ProjectSentStart {
        let label = newLabel()
        let commands = RunCommandApproval(run.slots)
        // The server keeps no labels for this. A Tab that was added since the start gets none, wherever it is now.
        let slots = Set(run.slots.map(\.slot))
        let origins = (run.arrangement.flatMap(RunArrangement.init(decoding:))?.origins ?? [:]).filter { slots.contains($0.key) }
        let request = RunStartRequest(
            commandsHash: runsCommands && !commands.isEmpty ? commands.hash : nil,
            // Without a hash the server refuses to type anything that wasn't shown.
            commands: runsCommands || commands.isEmpty ? nil : false,
            from: ProjectRuns.fromArrangement, client: clientName,
            columns: grid.map { Int($0.columns) }, rows: grid.map { Int($0.rows) },
            labels: [ProjectSlotRequest.projectLabel: projectID, ProjectRunOpenState.startLabel: label],
            slotLabels: origins.isEmpty ? nil : origins.mapValues { [ProjectSlotRequest.slotLabel: $0.text] },
            tags: BelfryTerminalTags.project(named: name),
            requestID: UUID().uuidString.lowercased())
        return ProjectSentStart(
            request: request, source: .lostRun(.init(
                id: run.id, slots: run.slots.map(\.slot), commandsHash: commands.hash, runsCommands: runsCommands, needsPaste: commands.needsPaste)),
            start: .init(label: label, slots: [], isFromArrangement: true), sentAt: .init(clock))
    }

    /// A hash that no commands have. When nothing is left to adopt, a Belfry that doesn't know
    /// `adoptOnly` goes on to an ordinary start. It refuses that for this hash, also for a Project
    /// without commands, which it would start when no hash was sent.
    static let refusedHash = String(repeating: "0", count: 64)

    /// All three always: an older server ignores `adoptOnly`, and an older helper drops it.
    private static func adoptionRequest(_ definition: ProjectRunDefinition) -> RunStartRequest {
        RunStartRequest(definition: definition.definition, commandsHash: refusedHash, adopt: true, adoptOnly: true)
    }

    /// A command that a start can't run doesn't keep running terminals from being adopted.
    private static func definitionForAdopting(_ project: Project) throws(ProjectRunDefinition.Problem) -> ProjectRunDefinition {
        do {
            return try ProjectRunDefinition.make(project)
        } catch {
            var project = project
            project.runStartupCommandsOnOpen = false
            return try ProjectRunDefinition.make(project)
        }
    }

    // MARK: - Sending

    private func run(_ begin: (ProjectRunOpenState, ProjectRunOpenStep), start: RunStartRequest?, adoption: RunStartRequest?) async
        -> (ProjectRunOpenState, ProjectRunOutcome) {
        var (state, step) = begin
        while true {
            switch step {
            case .done(let outcome):
                finish(outcome)
                return (state, outcome)
            case .ask(let question):
                guard !Task.isCancelled, isWanted() else {
                    let outcome = state.cancelled()
                    finish(outcome)
                    return (state, outcome)
                }
                step = state.next(await answer(question, start: start, adoption: adoption))
                // The gateway client says the same for a cancelled call as for a lost helper.
                if Task.isCancelled, case .done(.failed) = step { step = .done(.cancelled) }
            }
        }
    }

    private func finish(_ outcome: ProjectRunOutcome) {
        logger.notice("project run \(self.projectID, privacy: .public) on \(self.server.logLabel, privacy: .public): \(outcome.logName, privacy: .public)")
        switch outcome {
        case .unclear: onUnclear(server.pin)
        case .running(let running): sentStarts.saw(running, for: key)
        default: break
        }
    }

    private func answer(_ question: ProjectRunOpenStep.Question, start: RunStartRequest?, adoption: RunStartRequest?) async -> ProjectRunOpenStep.Answer {
        let target = server.target
        switch question {
        case .run:
            let answer = Self.reply(await ask(.run(target, projectID: projectID))) { if case .run(let run) = $0 { run } else { nil } }
            lastRun = try? answer.get()
            return .run(answer)
        case .terminals:
            let answer = Self.reply(await ask(.terminals(target, labels: [:]))) { if case .terminals(let list) = $0 { list } else { nil } }
            lastList = (try? answer.get()) ?? []
            return .terminals(answer)
        case .join(let id):
            return .joined(Self.reply(await ask(.runAddMembers(target, projectID: projectID, terminals: [id]))) { if case .run(let run) = $0 { run } else { nil } })
        case .start:
            if firstSentAt != nil, let sent, sent.needsPaste {
                // Cancelled while the server was asked: nothing more goes out.
                guard await pastesNow(), !Task.isCancelled, isWanted() else { return .started(.failure(ProjectRunOpenState.noAnswer)) }
            }
            if let sent { sentStarts.note(sent, for: key, at: .init(clock)) }
            return .started(await sendStart(start, limit: limitOfNextCopy()))
        case .mayRepeat:
            guard let sentAt = sent?.sentAt else { return .mayRepeat(nil) }
            return .mayRepeat(await mayRepeat(knew: knewStarts, sentAt: sentAt, knowsStarts))
        case .adopt(let own):
            var request = adoption
            if own { request?.arrangement = start?.arrangement }
            return .started(await sendStart(request))
        case .wait:
            await clock.sleep(for: Self.pollInterval)
            return .waited
        }
    }

    /// How long to wait for the answer to the next copy of a start or a restart.
    func limitOfNextCopy() -> Duration {
        let since = firstSentAt ?? clock.uptime
        firstSentAt = since
        return max(Self.answerLimit, min(Self.startLimit, since + Self.repeatLimit - clock.uptime))
    }

    /// The one rule for sending a start or a restart again that got no answer: the server was sure
    /// to know it by its id before the first copy (`knew`), is so now, and still remembers it. Nil
    /// when the server didn't say, or time is up.
    func mayRepeat(knew: Bool?, sentAt: RemoteSentCreate.Moment, _ knows: () async -> Bool?) async -> Bool? {
        guard knew == true else { return knew }
        guard let since = firstSentAt, let knows = await knows(), clock.uptime < since + Self.repeatLimit,
              ProjectSentStart.isRemembered(sentAt, at: .init(clock)) else { return nil }
        guard knows else { return false }
        logger.notice("project run \(self.projectID, privacy: .public) on \(self.server.logLabel, privacy: .public): no answer; sending the same again")
        return true
    }

    /// Whether the server knows a start by its id, asked now: a wrong yes can run the commands
    /// twice. Nil when it doesn't answer.
    private func knowsStarts() async -> Bool? {
        guard let passes = await calls.passesStartIDs() else { return nil }
        guard passes else { return false }
        guard case .success(.info(let info)) = await ask(.info(server.target)) else { return nil }
        return info.offers(ServerCapability.projectsRunsStartOnce)
    }

    /// Asked now, since on a server that types commands as keys another text could run than was
    /// approved. No answer means no. So does an older helper: a command that the server left out
    /// would get no word.
    func pastesNow() async -> Bool {
        guard await calls.passesInputNotTyped(), case .success(.info(let info)) = await ask(.info(server.target)) else { return false }
        return info.offers(ServerCapability.terminalsInputPaste)
    }

    private func sendStart(_ request: RunStartRequest?, limit: Duration = startLimit) async -> Result<GatewayRunStarted, GatewayCallError> {
        guard let request else { return .failure(.helperNotConnected) }
        return Self.reply(await ask(.runStart(server.target, projectID: projectID, request), limit: limit)) {
            if case .runStarted(let started) = $0 { started } else { nil }
        }
    }

    /// A call without an answer in time failed. Time that this Mac sleeps doesn't count.
    func ask(_ call: GatewayCall, limit: Duration = answerLimit) async -> Result<GatewayReply, GatewayCallError> {
        let (calls, clock) = (calls, clock)
        return await withTaskGroup(of: Result<GatewayReply, GatewayCallError>?.self) { group in
            group.addTask { await Self.send(call, to: calls) }
            group.addTask {
                await clock.sleep(uptime: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failure(ProjectRunOpenState.noAnswer)
        }
    }

    private static func send(_ call: GatewayCall, to calls: any GatewayCalling) async -> Result<GatewayReply, GatewayCallError> {
        do {
            return .success(try await calls.call(call))
        } catch {
            return .failure(error)
        }
    }

    static func reply<Value>(_ result: Result<GatewayReply, GatewayCallError>, _ value: (GatewayReply) -> Value?) -> Result<Value, GatewayCallError> {
        result.flatMap { reply in value(reply).map { .success($0) } ?? .failure(.other("unexpected reply")) }
    }
}

extension ProjectRunOutcome {
    /// Names only: never a server's text, a command or a Project's name.
    nonisolated var logName: String {
        switch self {
        case .running(let running): "running, \(running.terminals.count) terminals listed\(running.startedHere ? ", started here" : "")"
        case .older(let terminals): "\(terminals.count) terminals without a run"
        case .notRunning(let isLost): isLost ? "lost" : "not running"
        case .noRuns: "no runs"
        case .ending: "ending"
        case .watchOnly(let terminals, _): "watch only, \(terminals.count) terminals"
        case .mayNotStart: "may not start"
        case .limit: "limit"
        case .refused(let refusal): "refused: \(refusal.code) \(refusal.reason ?? "")"
        case .startOver: "start over"
        case .startedAndEnded: "started and ended"
        case .interrupted: "interrupted"
        case .unclear: "unclear"
        case .helperTooOld: "helper too old"
        case .unknownState: "unknown state"
        case .cancelled: "cancelled"
        case .failed: "failed"
        }
    }
}
