// ProjectRunOpenStepTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The rules alone: what each answer leads to, and what no order of answers may lead to.
nonisolated struct ProjectRunOpenStepTests {
    typealias State = ProjectRunOpenState
    typealias Step = ProjectRunOpenStep
    typealias Answer = ProjectRunOpenStep.Answer

    static let project = "6f1c1d2a-6e43-4c49-9c1b-8f6a3c2e4b10"
    static let start = State.Start(label: "mine", slots: ["s1", "s2"])
    static let device = TerminalCreator.device(name: "Batty", keyHash: "aa")

    static let lost = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, message: "")
    static let unreachable = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "")
    static let old = GatewayCallError.belfry(.http(status: 404, message: "not found"))

    static func refused(_ code: String, _ reason: String? = nil) -> GatewayCallError {
        .runRefused(RunRefusal(error: "no", code: code, reason: reason))
    }

    static let notFound = refused(BelfryErrorCode.notFound)
    static let running = refused(BelfryErrorCode.conflict, RunRefusal.Reason.running)
    static let commands = refused(BelfryErrorCode.conflict, RunRefusal.Reason.commands)
    static let nothingToAdopt = refused("conflict", "nothingToAdopt")
    static let notPermitted = refused(BelfryErrorCode.notPermitted)

    static func run(_ id: String, _ state: RunState, slots: [String] = [], project: String = project) -> RunStatus {
        RunStatus(id: id, projectId: project, state: state, membersRevision: 1, snapshot: RunSnapshotSummary(name: "Site", folder: "/", tabs: 2),
                  slots: slots.map { RunSlot(slot: $0, terminal: "t-\($0)", state: .running) }, connected: [], arrangementRevision: 0,
                  startedAt: Date(timeIntervalSince1970: 1), startedBy: .local("x"))
    }

    static func terminal(_ id: String, _ state: TerminalState = .running, creator: TerminalCreator = device, labels: [String: String] = ["batty.project": project]) -> TerminalInfo {
        var info = TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 1), columns: 80, rows: 24, creator: creator, labels: labels)
        info.state = state
        return info
    }

    static let mine = ["batty.project": project, State.startLabel: "mine"]
    static let copied = terminal("copied", creator: .local(client: "claude"))

    /// The steps after `begin`, one for each answer.
    private func steps(_ begin: (State, Step), _ answers: Answer...) -> [Step] {
        var state = begin.0
        return answers.map { state.next($0) }
    }

    private func last(_ begin: (State, Step), _ answers: Answer...) -> Step? {
        var state = begin.0
        return answers.map { state.next($0) }.last
    }

    private var look: (State, Step) { State.look(projectID: Self.project) }
    private var sent: (State, Step) { State.start(projectID: Self.project, runBefore: "old", Self.start) }
    private var adopting: (State, Step) { State.adopt(projectID: Self.project) }

    @Test func everyAnswerToALookHasOneNextStep() {
        #expect(look.1 == .ask(.run))
        #expect(steps(look, .run(.failure(Self.notFound)), .terminals(.success([]))) == [.ask(.terminals), .done(.notRunning(isLost: false))])
        #expect(last(look, .run(.success(Self.run("old", .ended))), .terminals(.success([Self.terminal("t", .exited(code: 0))]))) == .done(.notRunning(isLost: false)))
        #expect(last(look, .run(.success(Self.run("old", .lost))), .terminals(.success([]))) == .done(.notRunning(isLost: true)))
        #expect(last(look, .run(.success(Self.run("r", .ending)))) == .done(.ending))
        #expect(last(look, .run(.failure(Self.old))) == .done(.noRuns))
        #expect(last(look, .run(.failure(.helperTooOld))) == .done(.helperTooOld))
        #expect(last(look, .run(.failure(Self.unreachable))) == .done(.failed(Self.unreachable)))
        #expect(last(look, .run(.failure(Self.notFound)), .terminals(.failure(Self.lost))) == .done(.failed(Self.lost)))
        // Another path's 404 isn't an old Belfry.
        #expect(last(look, .run(.failure(Self.notFound)), .terminals(.failure(Self.old))) == .done(.failed(Self.old)))

        let live = Self.run("r", .running, slots: ["a"])
        let member = Self.terminal("t-a"), stray = Self.terminal("stray"), gone = Self.terminal("gone", .exited(code: 0))
        #expect(steps(look, .run(.success(live)), .terminals(.success([member, stray, gone, Self.copied])), .joined(.failure(Self.notPermitted)))
            == [.ask(.terminals), .ask(.join("stray")),
                .done(.running(ProjectRunning(run: live, terminals: [member, stray, gone, Self.copied], notJoined: ["stray"])))])

        let older = [Self.terminal("a"), Self.terminal("b")]
        #expect(steps(look, .run(.failure(Self.notFound)), .terminals(.success(older)), .run(.failure(Self.notFound)))
            == [.ask(.terminals), .ask(.run), .done(.older(older))])
        // A start that finished between the two answers.
        #expect(steps(look, .run(.failure(Self.notFound)), .terminals(.success([member])), .run(.success(live)), .terminals(.success([member]))).last
            == .done(.running(ProjectRunning(run: live, terminals: [member]))))
        #expect(last(look, .run(.failure(Self.notFound)), .terminals(.success([Self.copied, older[0]])), .run(.failure(Self.notFound)))
            == .done(.watchOnly([older[0]], .unprovenTerminals)))
    }

    @Test func everyRefusalOfAStartHasItsOwnOutcome() {
        #expect(sent.1 == .ask(.start))
        #expect(last(sent, .started(.failure(Self.notPermitted))) == .done(.mayNotStart))
        #expect(last(sent, .started(.failure(Self.commands))) == .done(.startOver))
        #expect(last(sent, .started(.failure(Self.refused("conflict", "changed")))) == .done(.startOver))
        let full = Self.refused(BelfryErrorCode.limitReached)
        #expect(last(sent, .started(.failure(full))) == .done(.limit(full)))
        #expect(last(sent, .started(.failure(.belfry(.limit(.atCapacity))))) == .done(.limit(.belfry(.limit(.atCapacity)))))
        #expect(last(sent, .started(.failure(Self.refused("invalid_request")))) == .done(.refused(RunRefusal(error: "no", code: "invalid_request"))))
        #expect(last(sent, .started(.failure(Self.old))) == .done(.failed(Self.old)))
        #expect(last(sent, .started(.failure(Self.unreachable))) == .done(.failed(Self.unreachable)))
        let live = GatewayRunStarted(started: false, adopted: false, run: Self.run("r", .ending), results: [])
        #expect(last(sent, .started(.success(live))) == .done(.ending))

        let older = Self.terminal("a")
        #expect(steps(sent, .started(.failure(Self.running)), .terminals(.success([older])), .started(.failure(Self.notPermitted)))
            == [.ask(.terminals), .ask(.adopt(own: false)), .done(.watchOnly([older], .notPermitted))])
        #expect(last(sent, .started(.failure(Self.running)), .terminals(.success([older, Self.copied]))) == .done(.watchOnly([older], .unprovenTerminals)))
        // What an older server, and one that knows `adoptOnly`, say when nothing is left to adopt.
        for nothing in [Self.commands, Self.nothingToAdopt] {
            #expect(last(adopting, .terminals(.success([older])), .started(.failure(nothing))) == .done(.startOver))
            #expect(last(sent, .started(.failure(Self.running)), .terminals(.success([Self.terminal("t", labels: Self.mine)])), .started(.failure(nothing)))
                == .done(.startedAndEnded(nil)))
            #expect(last(sent, .started(.failure(Self.lost)), .run(.failure(Self.notFound)), .terminals(.success([older])), .started(.failure(nothing)))
                == .done(.unclear(nothing)))
        }
        #expect(last(adopting, .terminals(.success([older])), .started(.failure(Self.lost)), .run(.failure(Self.notFound))) == .done(.failed(Self.lost)))
    }

    /// The table "A lost answer" of #1023's plan.
    @Test func aLostAnswerIsLookedUpBeforeAnythingIsSent() {
        #expect(last(sent, .started(.failure(Self.lost))) == .ask(.run))
        func after(_ run: Result<RunStatus, GatewayCallError>) -> Step? { last(sent, .started(.failure(Self.lost)), .run(run)) }
        #expect(after(.success(Self.run("new", .running))) == .ask(.terminals))
        let ended = Self.run("new", .ended, slots: ["s1"])
        #expect(after(.success(ended)) == .done(.startedAndEnded(ended)))
        #expect(after(.success(Self.run("new", .ended, slots: ["x"]))) == .done(.unclear(Self.lost)))
        #expect(after(.success(Self.run("new", .unknown("paused")))) == .done(.unclear(Self.lost)))
        #expect(after(.failure(Self.lost)) == .done(.unclear(Self.lost)))

        func then(_ list: [TerminalInfo]) -> Step? {
            last(sent, .started(.failure(Self.lost)), .run(.success(Self.run("old", .ended))), .terminals(.success(list)))
        }
        #expect(then([]) == .ask(.run))
        #expect(then([Self.terminal("t", labels: ["other": "x"])]) == .ask(.run))
        #expect(then([Self.terminal("t", labels: Self.mine)]) == .ask(.wait))
        #expect(then([Self.terminal("t", .exited(code: 1), labels: Self.mine)]) == .ask(.wait))
        // Another Mac's: it runs, so the start isn't sent again.
        #expect(then([Self.terminal("t")]) == .ask(.adopt(own: false)))
        #expect(last(sent, .started(.failure(Self.lost)), .run(.failure(Self.notFound)), .terminals(.failure(Self.lost))) == .done(.unclear(Self.lost)))
        #expect(last(sent, .started(.failure(Self.lost)), .run(.failure(Self.notFound)), .terminals(.success([])), .run(.failure(Self.notFound)), .started(.failure(Self.lost)))
            == .done(.unclear(Self.lost)))

        // It started between the two answers, and the server has restarted, or forgot its terminals.
        func again(_ run: Result<RunStatus, GatewayCallError>) -> Step? {
            last(sent, .started(.failure(Self.lost)), .run(.failure(Self.notFound)), .terminals(.success([])), .run(run))
        }
        #expect(again(.failure(Self.notFound)) == .ask(.start))
        #expect(again(.success(Self.run("old", .ended))) == .ask(.start))
        let gone = Self.run("new", .lost, slots: ["s1"])
        #expect(again(.success(gone)) == .done(.startedAndEnded(gone)))
        #expect(again(.success(Self.run("new", .running))) == .ask(.terminals))
        #expect(again(.failure(Self.lost)) == .done(.unclear(Self.lost)))
    }

    @Test func aStartWithATerminalOnTheServerIsAwaitedFiveTimesAndNeverRepeated() {
        for (final, expected) in [([Self.terminal("t", labels: Self.mine)], Step.ask(.adopt(own: true))),
                                  ([Self.terminal("t", .exited(code: 0), labels: Self.mine)], .done(.startedAndEnded(nil))),
                                  // Ended, and removed from the server's list meanwhile.
                                  ([], .done(.startedAndEnded(nil)))] {
            var state = sent.0
            _ = state.next(.started(.failure(Self.lost)))
            _ = state.next(.run(.failure(Self.notFound)))
            #expect(state.next(.terminals(.success([Self.terminal("t", labels: Self.mine)]))) == .ask(.wait))
            for poll in 1...5 {
                #expect(state.next(.waited) == .ask(.run))
                #expect(state.next(.run(.failure(Self.notFound))) == .ask(.terminals))
                #expect(state.next(.terminals(.success(final))) == (poll < 5 ? .ask(.wait) : expected))
            }
        }
    }

    /// Its last program ended after the server had said that it runs.
    @Test func aRunThatEndsBetweenTwoQuestionsIsNotShownAsRunning() {
        let live = Self.run("r", .running, slots: ["s1"]), over = Self.run("r", .ended, slots: ["s1"])
        let gone = Answer.terminals(.success([Self.terminal("t-s1", .exited(code: 0))]))
        #expect(steps(look, .run(.success(live)), gone, .run(.success(over)), gone)
            == [.ask(.terminals), .ask(.run), .ask(.terminals), .done(.notRunning(isLost: false))])
        // The list left out a terminal that this version can't read. It is asked once.
        #expect(last(look, .run(.success(live)), .terminals(.success([])), .run(.success(live))) == .done(.running(ProjectRunning(run: live, terminals: []))))
        // One that this Mac may not see runs.
        var hidden = live
        hidden.slots = [RunSlot(slot: "x", state: .running, visible: false)]
        #expect(last(look, .run(.success(hidden)), .terminals(.success([]))) == .done(.running(ProjectRunning(run: hidden, terminals: []))))

        let theirs = Self.run("r", .running, slots: ["x"]), theirsOver = Self.run("r", .ended, slots: ["x"])
        func already(_ run: RunStatus) -> Answer { .started(.success(GatewayRunStarted(started: false, adopted: false, run: run, results: []))) }
        #expect(last(sent, already(theirs), gone, .run(.success(theirsOver))) == .done(.startOver))
        #expect(last(sent, .started(.failure(Self.lost)), .run(.success(live)), gone, .run(.success(over))) == .done(.startedAndEnded(over)))
        #expect(last(sent, .started(.failure(Self.lost)), .run(.success(live)), gone, .run(.failure(Self.notFound))) == .done(.startedAndEnded(live)))
        #expect(last(sent, .started(.failure(Self.lost)), .run(.success(theirs)), gone, .run(.failure(Self.notFound))) == .done(.unclear(nil)))
    }

    /// Belfry says "internal" when it couldn't store the run or start any terminal.
    @Test func aStartThatFailedOnTheServerIsNotRepeated() {
        let failed = Self.refused(BelfryErrorCode.internal)
        #expect(steps(sent, .started(.failure(failed)), .run(.failure(Self.notFound)), .terminals(.success([])))
            == [.ask(.run), .ask(.terminals), .done(.refused(RunRefusal(error: "no", code: BelfryErrorCode.internal)))])
        #expect(last(sent, .started(.failure(failed)), .run(.failure(Self.notFound)), .terminals(.success([Self.terminal("t", labels: Self.mine)]))) == .ask(.wait))
    }

    /// A helper that didn't answer in two minutes may still send it.
    @Test func aStartGivenUpOnIsNotRepeated() {
        #expect(steps(sent, .started(.failure(State.noAnswer)), .run(.failure(Self.notFound)), .terminals(.success([])))
            == [.ask(.run), .ask(.terminals), .done(.unclear(State.noAnswer))])
    }

    @Test func anUnknownStateNeverStarts() {
        #expect(last(look, .run(.success(Self.run("r", .unknown("paused"))))) == .done(.unknownState))
        #expect(last(look, .run(.success(Self.run("r", .ended, project: "0b8f3c1e-6a55-4c0e-9d0c-3f5a7c1b2d4e")))) == .done(.unknownState))
        // A terminal in a state of a newer server may run.
        let odd = Self.terminal("t", .unknown("paused"))
        #expect(last(look, .run(.failure(Self.notFound)), .terminals(.success([odd])), .run(.failure(Self.notFound))) == .done(.older([odd])))
        #expect(last(look, .terminals(.success([]))) == .done(.unknownState))
        #expect(last(look, .run(.failure(Self.refused("a new code")))) == .done(.refused(RunRefusal(error: "no", code: "a new code"))))
    }

    // MARK: - Every order of answers

    private struct Seen: Hashable {
        var starts = 0
        /// A start was sent and its answer was lost.
        var isOpen = false
        /// The server said that it failed inside.
        var hasFailed = false
        /// Since the last start was sent, something showed that the Project runs, ran, or may run.
        var hasSign = false
        var adopted = false
        /// The newest answers say that nothing runs.
        var runIsOver = false, listIsEmpty = false
    }

    private static func answers(to question: Step.Question) -> [Answer] {
        let errors = [lost, State.noAnswer, unreachable, old, notFound, notPermitted, running, commands, nothingToAdopt, .helperTooOld, refused("a new code", "a new reason"),
                      refused(BelfryErrorCode.internal), refused(BelfryErrorCode.limitReached), .helperNotConnected]
        let states: [RunState] = [.running, .ending, .ended, .lost, .unknown("paused")]
        let runs = states.flatMap { state in [run("old", state), run("new", state, slots: ["s1"]), run("new", state, slots: ["x"])] }
        switch question {
        case .run:
            return runs.map { .run(.success($0)) } + [.run(.success(run("new", .ended, project: "x")))] + errors.map { .run(.failure($0)) }
        case .terminals:
            let lists = [[], [terminal("t", labels: [:])], [terminal("t")], [terminal("t", .exited(code: 0))], [copied], [terminal("t"), copied],
                         [terminal("t", .unknown("paused"))], [terminal("t", labels: mine)], [terminal("t", .exited(code: 0), labels: mine)],
                         [terminal("t", creator: .local(client: "claude"), labels: mine)]]
            return lists.map { .terminals(.success($0)) } + errors.map { .terminals(.failure($0)) }
        case .start, .adopt:
            return runs.map { .started(.success(GatewayRunStarted(started: false, adopted: false, run: $0, results: []))) }
                + [.started(.success(GatewayRunStarted(started: true, adopted: question != .start, run: run("new", .running, slots: ["s1"]), results: [])))]
                + errors.map { .started(.failure($0)) }
        case .join:
            return [.joined(.success(run("new", .running))), .joined(.success(run("other", .running)))] + errors.map { .joined(.failure($0)) }
        case .wait:
            return [.waited]
        }
    }

    /// Every state that any order of answers leads to, with what was seen on the way.
    @Test func noPathStartsMoreThanTwiceOrAfterASignOfTheProject() {
        var visited: [Seen: [(State, Step)]] = [:]
        var stack: [(state: State, step: Step, seen: Seen, isStart: Bool, depth: Int)] = [
            (look.0, look.1, Seen(), false, 0), (adopting.0, adopting.1, Seen(), false, 0), (sent.0, sent.1, Seen(), true, 0),
        ]
        var repeats = 0, outcomes = 0
        while let (state, step, before, isStart, depth) = stack.popLast() {
            var seen = before
            guard depth < 100 else {
                Issue.record("no end")
                return
            }
            switch step {
            case .done(let outcome):
                outcomes += 1
                switch outcome {
                case .refused where seen.hasFailed: #expect(seen.runIsOver && seen.listIsEmpty && !seen.hasSign)
                case .failed, .startOver, .notRunning, .older, .cancelled, .refused, .limit, .mayNotStart, .noRuns, .helperTooOld, .unknownState:
                    // They say that nothing was started.
                    #expect(!seen.isOpen, "\(outcome)")
                default: break
                }
                if case .notRunning = outcome { #expect(!isStart && seen.runIsOver && seen.listIsEmpty) }
                var state = state
                for answer in Self.answers(to: .run) {
                    guard case .done = state.next(answer) else {
                        Issue.record("goes on after \(outcome)")
                        return
                    }
                }
            case .ask(let question):
                if question == .start {
                    #expect(isStart)
                    seen.starts += 1
                    #expect(seen.starts <= 2 && !seen.adopted && !seen.hasSign)
                    if seen.starts == 2 {
                        repeats += 1
                        #expect(seen.isOpen && !seen.hasFailed && seen.runIsOver && seen.listIsEmpty)
                    }
                }
                if case .adopt = question { seen.adopted = true }
                for answer in Self.answers(to: question) {
                    var next = state, after = seen
                    switch answer {
                    case .run(.success(let run)):
                        after.runIsOver = run.projectId == Self.project && (run.state == .ended || run.state == .lost)
                        if isStart, !after.runIsOver || run.id != "old" { after.hasSign = true }
                    case .run(.failure(let error)): after.runIsOver = error == Self.notFound
                    case .terminals(.success(let list)):
                        after.listIsEmpty = !list.contains { terminal in
                            if case .exited = terminal.state { return false }
                            return terminal.labels["batty.project"] != nil
                        }
                        if !after.listIsEmpty || list.contains(where: { $0.labels[State.startLabel] == "mine" }) { after.hasSign = true }
                    case .terminals(.failure): after.listIsEmpty = false
                    case .started(.failure(let error)) where question == .start: 
                        if error.leavesOutcomeOpen { after.isOpen = true } else { after.hasSign = true }
                        after.hasFailed = error == Self.refused(BelfryErrorCode.internal)
                    case .started(.success): if question == .start { after.hasSign = true }
                    default: break
                    }
                    let following = next.next(answer)
                    // Each outcome is checked where it comes up; only states to go on from are remembered.
                    if case .ask = following {
                        guard !visited[after, default: []].contains(where: { $0.1 == following && $0.0 == next }) else { continue }
                        visited[after, default: []].append((next, following))
                    }
                    stack.append((next, following, after, isStart, depth + 1))
                }
            }
        }
        #expect(repeats > 0 && outcomes > 100)
    }
}
