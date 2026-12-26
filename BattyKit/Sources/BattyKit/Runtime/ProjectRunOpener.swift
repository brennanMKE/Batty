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

    private let projectID: String
    private let server: RemoteServerRef
    private let calls: any GatewayCalling
    private let clientName: String
    private let clock: any SchedulingClock
    private let newLabel: () -> String
    /// A start got no clear answer, so terminals of ours may run on the server (its pin).
    private let onUnclear: (String) -> Void
    /// What the last look allows, once.
    private var allowed: Allowed?

    private enum Allowed {
        case start(runBefore: String?)
        case adopt([TerminalInfo])
    }

    init(projectID: UUID, server: RemoteServerRef, calls: any GatewayCalling, clientName: String = BelfryTerminalTags.currentClientName,
         clock: any SchedulingClock = SystemClock(), newLabel: @escaping () -> String = { UUID().uuidString.lowercased() },
         onUnclear: @escaping (String) -> Void) {
        self.projectID = projectID.uuidString.lowercased()
        self.server = server
        self.calls = calls
        self.clientName = clientName
        self.clock = clock
        self.newLabel = newLabel
        self.onUnclear = onUnclear
    }

    /// Whether the Project runs on the server. Starts nothing.
    func look() async -> ProjectRunOutcome {
        allowed = nil
        let (state, outcome) = await run(ProjectRunOpenState.look(projectID: projectID), start: nil, adoption: nil)
        switch outcome {
        case .notRunning: allowed = .start(runBefore: state.runBefore)
        case .older(let terminals): allowed = .adopt(terminals)
        default: break
        }
        return outcome
    }

    /// Starts the Project with the commands in `definition`, which the user approved. `project` is
    /// the one that `definition` was made from. Without a look right before that ended with
    /// `.notRunning`, it sends nothing.
    func start(_ definition: ProjectRunDefinition, of project: Project, grid: TerminalGrid? = nil) async -> ProjectRunOutcome {
        guard case .start(let runBefore) = allowed, definition.project.id == projectID else { return .startOver }
        allowed = nil
        let label = newLabel()
        let start = startRequest(definition, of: project, label: label, grid: grid)
        let begin = ProjectRunOpenState.start(projectID: projectID, runBefore: runBefore,
                                              .init(label: label, slots: Set(definition.project.tabs.map(\.id))))
        return await run(begin, start: start, adoption: Self.adoptionRequest(definition)).1
    }

    /// Has the server take the Project's running terminals into a run. Starts nothing, also when
    /// they have ended by then. Only after a look that ended with `.older`.
    func adopt(_ project: Project) async -> ProjectRunOutcome {
        guard case .adopt(let terminals) = allowed, project.id.uuidString.lowercased() == projectID else { return .startOver }
        allowed = nil
        do throws(ProjectRunDefinition.Problem) {
            let definition = try Self.definitionForAdopting(project)
            return await run(ProjectRunOpenState.adopt(projectID: projectID), start: nil, adoption: Self.adoptionRequest(definition)).1
        } catch {
            return .watchOnly(terminals, .cannotDescribe(error))
        }
    }

    // MARK: - Requests

    private func startRequest(_ definition: ProjectRunDefinition, of project: Project, label: String, grid: TerminalGrid?) -> RunStartRequest {
        // The labels that an older Batty finds a Project's terminals by. Nothing here reads the place.
        let places = definition.origins.map { ($0.slot, [ProjectSlotRequest.slotLabel: "\($0.pane).\($0.tab)"]) }
        return RunStartRequest(
            definition: definition.definition, commandsHash: definition.commandsHash, client: clientName,
            columns: grid.map { Int($0.columns) }, rows: grid.map { Int($0.rows) },
            labels: [ProjectSlotRequest.projectLabel: projectID, ProjectRunOpenState.startLabel: label],
            slotLabels: Dictionary(places, uniquingKeysWith: { first, _ in first }),
            tags: BelfryTerminalTags.project(named: project.name),
            arrangement: RunArrangement.initial(for: definition, layout: project.layout).encoded())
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
                guard !Task.isCancelled else {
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
        if case .unclear = outcome { onUnclear(server.pin) }
    }

    private func answer(_ question: ProjectRunOpenStep.Question, start: RunStartRequest?, adoption: RunStartRequest?) async -> ProjectRunOpenStep.Answer {
        let target = server.target
        switch question {
        case .run:
            return .run(Self.reply(await ask(.run(target, projectID: projectID))) { if case .run(let run) = $0 { run } else { nil } })
        case .terminals:
            return .terminals(Self.reply(await ask(.terminals(target, labels: [:]))) { if case .terminals(let list) = $0 { list } else { nil } })
        case .join(let id):
            return .joined(Self.reply(await ask(.runAddMembers(target, projectID: projectID, terminals: [id]))) { if case .run(let run) = $0 { run } else { nil } })
        case .start:
            return .started(await sendStart(start))
        case .adopt(let own):
            var request = adoption
            if own { request?.arrangement = start?.arrangement }
            return .started(await sendStart(request))
        case .wait:
            await clock.sleep(for: Self.pollInterval)
            return .waited
        }
    }

    private func sendStart(_ request: RunStartRequest?) async -> Result<GatewayRunStarted, GatewayCallError> {
        guard let request else { return .failure(.helperNotConnected) }
        return Self.reply(await ask(.runStart(server.target, projectID: projectID, request), limit: Self.startLimit)) {
            if case .runStarted(let started) = $0 { started } else { nil }
        }
    }

    /// A call without an answer in time failed. Time that this Mac sleeps doesn't count.
    private func ask(_ call: GatewayCall, limit: Duration = answerLimit) async -> Result<GatewayReply, GatewayCallError> {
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

    private static func reply<Value>(_ result: Result<GatewayReply, GatewayCallError>, _ value: (GatewayReply) -> Value?) -> Result<Value, GatewayCallError> {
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
        case .unclear: "unclear"
        case .helperTooOld: "helper too old"
        case .unknownState: "unknown state"
        case .cancelled: "cancelled"
        case .failed: "failed"
        }
    }
}
