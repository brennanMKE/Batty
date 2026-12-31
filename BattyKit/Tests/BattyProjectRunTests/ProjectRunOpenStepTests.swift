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
    static let interrupted = refused("conflict", "interrupted")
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

    /// The server doesn't know a start by its id.
    static let no = Answer.mayRepeat(false)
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

    // MARK: - Terminals that are being ended

    private static let dying = terminal("dying", labels: ["batty.project": project, "belfry.run": "old"])
    private static let ended = Answer.run(.success(run("old", .ended)))

    /// The list still has what the run before left, and one without a run, as an older Batty makes it.
    @Test func whatAnEarlierRunLeftDoesNotJoin() {
        let live = Self.run("r", .running, slots: ["a"]), member = Self.terminal("t-a", labels: ["batty.project": Self.project, "belfry.run": "R"])
        #expect(steps(look, .run(.success(live)), .terminals(.success([Self.dying, member]))).last
            == .done(.running(ProjectRunning(run: live, terminals: [Self.dying, member]))))
        let older = Self.terminal("older")
        #expect(steps(look, .run(.success(live)), .terminals(.success([Self.dying, member, older]))).last == .ask(.join("older")))
    }

    /// With Belfry 0.4.3 or later: on its way out, although it carries no run.
    @Test func whatTheServerIsEndingIsLeftOutAndTheRestJoins() {
        let live = Self.run("r", .running, slots: ["a"]), list = [Self.terminal("t-a"), Self.terminal("b"), Self.terminal("c")]
        func refusal(_ terminals: [String]?) -> Answer {
            .joined(.failure(.runRefused(RunRefusal(error: "no", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.notRunning, terminals: terminals))))
        }
        let joined = Self.run("r", .running, slots: ["a", "c"])
        #expect(steps(look, .run(.success(live)), .terminals(.success(list)), refusal(["B"]), .joined(.success(joined))).suffix(3)
            == [.ask(.join("b")), .ask(.join("c")), .done(.running(ProjectRunning(run: joined, terminals: list)))])
        // Not about this terminal, so nobody knows why it stays outside.
        for terminals in [nil, [], ["x"]] {
            #expect(last(look, .run(.success(live)), .terminals(.success(Array(list.prefix(2)))), refusal(terminals))
                == .done(.running(ProjectRunning(run: live, terminals: Array(list.prefix(2)), notJoined: ["b"]))))
        }
    }

    @Test func terminalsBeingEndedAreWaitedFor() {
        let list = Answer.terminals(.success([Self.dying]))
        // The run is asked about once: only the list can say more.
        #expect(steps(look, Self.ended, list, Self.ended, .waited, list, .waited, .terminals(.success([])))
            == [.ask(.terminals), .ask(.run), .ask(.wait), .ask(.terminals), .ask(.wait), .ask(.terminals), .done(.notRunning(isLost: false))])
        // Another Mac started it again meanwhile: shown at once, and without them.
        let live = Self.run("new", .running, slots: ["a"]), new = Self.terminal("t-a", labels: ["batty.project": Self.project, "belfry.run": "new"])
        let both = Answer.terminals(.success([Self.dying, new]))
        #expect(steps(look, Self.ended, list, Self.ended, .waited, both, .run(.success(live)), both).suffix(3)
            == [.ask(.run), .ask(.terminals), .done(.running(ProjectRunning(run: live, terminals: [Self.dying, new])))])
        // Nobody is ending these: another run's, one without a run, and those of a server that restarted.
        #expect(last(look, Self.ended, .terminals(.success([Self.terminal("t")])), Self.ended) == .done(.older([Self.terminal("t")])))
        #expect(last(look, .run(.failure(Self.notFound)), list, .run(.failure(Self.notFound))) == .done(.older([Self.dying])))
        #expect(last(look, .run(.success(Self.run("old", .lost))), list, .run(.success(Self.run("old", .lost)))) == .done(.older([Self.dying])))
    }

    @Test func afterTheWaitTheyAreAdoptedAsBefore() {
        for list in [[Self.dying], [Self.dying, Self.terminal("older")]] {
            var (state, step) = look
            var waits = 0
            while case .ask(let question) = step {
                switch question {
                case .run: step = state.next(Self.ended)
                case .terminals: step = state.next(.terminals(.success(list)))
                case .wait:
                    waits += 1
                    step = state.next(.waited)
                default:
                    Issue.record("\(question)")
                    return
                }
            }
            #expect(step == .done(.older(list)) && waits == State.mostEndWaits && state.outlastsItsEnd)
        }
    }

    @Test func nothingToAdoptWhileTheyEndSaysSo() {
        let after = State.adopt(projectID: Self.project, outlastsItsEnd: true), list = Answer.terminals(.success([Self.dying]))
        let adopted = GatewayRunStarted(started: true, adopted: true, run: Self.run("new", .running, slots: ["a"]), results: [])
        #expect(steps(after, list, .started(.failure(Self.nothingToAdopt))) == [.ask(.adopt(own: false)), .done(.ending)])
        #expect(last(after, list, .started(.success(adopted))) == .done(.running(ProjectRunning(run: adopted.run, terminals: [Self.dying]))))
        // Gone by now, or nothing was waited for: look again.
        #expect(last(after, .terminals(.success([])), .started(.failure(Self.nothingToAdopt))) == .done(.startOver))
        #expect(last(after, list, .started(.failure(Self.commands))) == .done(.startOver))
        #expect(last(adopting, list, .started(.failure(Self.nothingToAdopt))) == .done(.startOver))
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
            #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.failure(Self.notFound)), .terminals(.success([older])), .started(.failure(nothing)))
                == .done(.unclear(nothing)))
        }
        #expect(last(adopting, .terminals(.success([older])), .started(.failure(Self.lost)), .run(.failure(Self.notFound))) == .done(.failed(Self.lost)))
    }

    /// The table "A lost answer" of #1023's plan.
    @Test func aLostAnswerIsLookedUpBeforeAnythingIsSent() {
        #expect(steps(sent, .started(.failure(Self.lost)), Self.no) == [.ask(.mayRepeat), .ask(.run)])
        func after(_ run: Result<RunStatus, GatewayCallError>) -> Step? { last(sent, .started(.failure(Self.lost)), Self.no, .run(run)) }
        #expect(after(.success(Self.run("new", .running))) == .ask(.terminals))
        let ended = Self.run("new", .ended, slots: ["s1"])
        #expect(after(.success(ended)) == .done(.startedAndEnded(ended)))
        #expect(after(.success(Self.run("new", .ended, slots: ["x"]))) == .done(.unclear(Self.lost)))
        #expect(after(.success(Self.run("new", .unknown("paused")))) == .done(.unclear(Self.lost)))
        #expect(after(.failure(Self.lost)) == .done(.unclear(Self.lost)))

        func then(_ list: [TerminalInfo]) -> Step? {
            last(sent, .started(.failure(Self.lost)), Self.no, .run(.success(Self.run("old", .ended))), .terminals(.success(list)))
        }
        #expect(then([]) == .ask(.run))
        #expect(then([Self.terminal("t", labels: ["other": "x"])]) == .ask(.run))
        #expect(then([Self.terminal("t", labels: Self.mine)]) == .ask(.wait))
        #expect(then([Self.terminal("t", .exited(code: 1), labels: Self.mine)]) == .ask(.wait))
        // Another Mac's: it runs, so the start isn't sent again.
        #expect(then([Self.terminal("t")]) == .ask(.adopt(own: false)))
        #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.failure(Self.notFound)), .terminals(.failure(Self.lost))) == .done(.unclear(Self.lost)))
        #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.failure(Self.notFound)), .terminals(.success([])), .run(.failure(Self.notFound)), .started(.failure(Self.lost)))
            == .done(.unclear(Self.lost)))

        // It started between the two answers, and the server has restarted, or forgot its terminals.
        func again(_ run: Result<RunStatus, GatewayCallError>) -> Step? {
            last(sent, .started(.failure(Self.lost)), Self.no, .run(.failure(Self.notFound)), .terminals(.success([])), .run(run))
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
            _ = state.next(Self.no)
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
        #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.success(live)), gone, .run(.success(over))) == .done(.startedAndEnded(over)))
        #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.success(live)), gone, .run(.failure(Self.notFound))) == .done(.startedAndEnded(live)))
        #expect(last(sent, .started(.failure(Self.lost)), Self.no, .run(.success(theirs)), gone, .run(.failure(Self.notFound))) == .done(.unclear(nil)))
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
        #expect(steps(sent, .started(.failure(State.noAnswer)), Self.no, .run(.failure(Self.notFound)), .terminals(.success([])))
            == [.ask(.mayRepeat), .ask(.run), .ask(.terminals), .done(.unclear(State.noAnswer))])
    }

    // MARK: - A server that knows a start by its id

    private static let may = Answer.mayRepeat(true)
    private static func made(_ run: RunStatus, started: Bool = true, results: [GatewayRunSlotResult] = []) -> Answer {
        .started(.success(GatewayRunStarted(started: started, adopted: false, run: run, results: results)))
    }

    @Test func aLostAnswerIsRepeatedWhenTheServerRemembersStarts() {
        #expect(steps(sent, .started(.failure(Self.lost)), Self.may) == [.ask(.mayRepeat), .ask(.start)])
        // Also one that the opener gave up waiting for.
        #expect(steps(sent, .started(.failure(State.noAnswer)), Self.may) == [.ask(.mayRepeat), .ask(.start)])
        var state = sent.0
        _ = state.next(.started(.failure(Self.lost)))
        #expect(state.next(Self.may) == .ask(.start))
        for error in [Self.lost, State.noAnswer, Self.unreachable, Self.lost] {
            #expect(state.next(.started(.failure(error))) == .ask(.wait))
            #expect(state.next(.waited) == .ask(.mayRepeat))
            #expect(state.next(Self.may) == .ask(.start))
        }
        // The fifth one. It is looked for, and not sent again.
        #expect(state.next(.started(.failure(Self.lost))) == .ask(.run))
        #expect(state.next(.run(.failure(Self.notFound))) == .ask(.terminals))
        #expect(state.next(.terminals(.success([]))) == .done(.unclear(Self.lost)))
        #expect(state.startsSent == 6 && !state.hasKeptAnswer)
    }

    @Test func aRepeatedAnswerIsCheckedBeforeItIsShown() {
        let then = Self.run("new", .running, slots: ["s1", "s2"])
        let results = [GatewayRunSlotResult(slot: "s1", status: 201, terminal: nil, error: nil), GatewayRunSlotResult(slot: "s2", status: 400, terminal: nil, error: nil)]
        func now(_ run: Result<RunStatus, GatewayCallError>, _ answer: Answer, _ more: Answer...) -> Step? {
            var state = sent.0
            for answer in [.started(.failure(Self.lost)), Self.may] { _ = state.next(answer) }
            #expect(state.next(answer) == .ask(.run))
            return ([.run(run)] + more).map { state.next($0) }.last
        }
        let made = Self.made(then, results: results), list = [Self.terminal("t-s1")]
        #expect(now(.success(then), made, .terminals(.success(list))) == .done(.running(ProjectRunning(run: then, terminals: list, startedHere: true, results: results))))
        for state in [RunState.ended, .lost] {
            let over = Self.run("new", state, slots: ["s1"])
            #expect(now(.success(over), made) == .done(.startedAndEnded(over)))
        }
        #expect(now(.failure(Self.notFound), made) == .done(.startedAndEnded(then)))
        #expect(now(.success(Self.run("new", .ending)), made) == .done(.ending))
        #expect(now(.success(Self.run("new", .unknown("paused"))), made) == .done(.unclear(nil)))
        #expect(now(.failure(Self.lost), made) == .done(.unclear(Self.lost)))
        // Another Mac started it again meanwhile: the results aren't about that run.
        let theirs = Self.run("theirs", .running, slots: ["x"])
        #expect(now(.success(theirs), made, .terminals(.success([Self.terminal("t-x")])))
            == .done(.running(ProjectRunning(run: theirs, terminals: [Self.terminal("t-x")]))))
        // Nothing was started, because of a run that is over now.
        #expect(now(.success(Self.run("theirs", .ended, slots: ["x"])), Self.made(theirs, started: false)) == .done(.startOver))
    }

    @Test func anInterruptedStartIsNotSentAgain() {
        func then(_ list: Result<[TerminalInfo], GatewayCallError>) -> Step? {
            last(sent, .started(.failure(Self.lost)), Self.may, .started(.failure(Self.interrupted)), .terminals(list))
        }
        #expect(steps(sent, .started(.failure(Self.lost)), Self.may, .started(.failure(Self.interrupted))).last == .ask(.terminals))
        #expect(then(.success([])) == .done(.interrupted))
        #expect(then(.success([Self.terminal("t", .exited(code: 0), labels: Self.mine)])) == .done(.interrupted))
        // They can run.
        #expect(then(.failure(Self.lost)) == .done(.unclear(Self.lost)))
        // The server was updated, and kept them.
        #expect(then(.success([Self.terminal("t", labels: Self.mine)])) == .ask(.adopt(own: true)))
    }

    /// "Internal" is an answer, and the server keeps it for the id.
    @Test func anInternalErrorIsNeverRepeated() {
        let failed = Self.refused(BelfryErrorCode.internal)
        #expect(last(sent, .started(.failure(failed))) == .ask(.run))
        #expect(steps(sent, .started(.failure(Self.lost)), Self.may, .started(.failure(failed)), .run(.failure(Self.notFound)), .terminals(.success([]))).suffix(3)
            == [.ask(.run), .ask(.terminals), .done(.unclear(failed))])
        #expect(last(sent, .started(.failure(Self.lost)), Self.may, .started(.failure(failed)), .run(.failure(Self.notFound)),
                     .terminals(.success([Self.terminal("t", labels: Self.mine)]))) == .ask(.wait))
    }

    /// An earlier open sent it, so also the first answer here can be an old one.
    @Test func anEarlierOpensStartIsCheckedToo() {
        var start = Self.start
        start.isRepeat = true
        let again = State.start(projectID: Self.project, runBefore: "new", start), then = Self.run("new", .running, slots: ["s1"])
        #expect(steps(again, Self.made(then), .run(.success(Self.run("new", .ended, slots: ["s1"])))).first == .ask(.run))
        // The run that was there before is that start's.
        let over = Self.run("new", .ended, slots: ["s1"])
        #expect(last(again, .started(.failure(Self.lost)), Self.no, .run(.success(over))) == .done(.startedAndEnded(over)))
        // The server didn't say whether it knows the id, so the second answer can be the first one's.
        #expect(steps(sent, .started(.failure(Self.lost)), .mayRepeat(nil), .run(.failure(Self.notFound)), .terminals(.success([])), .run(.failure(Self.notFound)),
                      Self.made(then)).suffix(2) == [.ask(.start), .ask(.run)])
        // Never blindly.
        #expect(last(again, .started(.failure(Self.lost)), Self.no, .run(.failure(Self.notFound)), .terminals(.success([]))) == .done(.unclear(Self.lost)))
        // A refusal says why, as for any other start.
        #expect(last(again, .started(.failure(Self.notPermitted))) == .done(.mayNotStart))
    }

    // MARK: - A start from what the server keeps of a lost run

    static let again = State.Start(label: "mine", slots: [], isFromArrangement: true)
    private static let lostRun = Answer.run(.success(run("old", .lost, slots: ["s1", "s2"])))
    private static let notLost = refused(BelfryErrorCode.conflict, RunRefusal.Reason.notLost)
    private var sentAgain: (State, Step) { State.start(projectID: Self.project, runBefore: "old", Self.again) }

    private static func member(_ slot: String, of run: String, label: String, _ state: TerminalState = .running) -> TerminalInfo {
        terminal("t-\(slot)", state, labels: ["batty.project": project, State.startLabel: label, ProjectRuns.runLabel: run])
    }

    /// The new run has the places of the lost one, so they say nothing.
    @Test func aLostRunIsNotTakenForTheStartFromIt() {
        // The start never arrived. Once more, on a server that doesn't know ids.
        #expect(steps(sentAgain, .started(.failure(Self.lost)), Self.no, Self.lostRun, .terminals(.success([])), Self.lostRun)
            == [.ask(.mayRepeat), .ask(.run), .ask(.terminals), .ask(.run), .ask(.start)])
        // Known by its id, and still no answer: nobody can say that it ran.
        var state = sentAgain.0
        _ = state.next(.started(.failure(Self.lost)))
        for _ in 0..<State.mostRepeats {
            #expect(state.next(.mayRepeat(true)) == .ask(.start))
            if state.next(.started(.failure(Self.lost))) == .ask(.wait) { _ = state.next(.waited) }
        }
        #expect(state.next(Self.lostRun) == .ask(.terminals))
        #expect(state.next(.terminals(.success([]))) == .done(.unclear(Self.lost)))
    }

    @Test func anotherMacsStartAgainIsNotOurs() {
        let theirs = Self.run("new", .running, slots: ["s1", "s2"])
        let list = [Self.member("s1", of: "new", label: "theirs"), Self.member("s2", of: "new", label: "theirs")]
        // It was faster: shown, and not taken for this one.
        #expect(last(sentAgain, .started(.success(GatewayRunStarted(started: false, adopted: false, run: theirs, results: []))), .terminals(.success(list)))
            == .done(.running(ProjectRunning(run: theirs, terminals: list))))
        #expect(last(sentAgain, .started(.failure(Self.lost)), Self.no, .run(.success(theirs)), .terminals(.success(list)))
            == .done(.running(ProjectRunning(run: theirs, terminals: list))))
        // The same places with this start's label: ours.
        let own = [Self.member("s1", of: "new", label: "mine"), Self.member("s2", of: "new", label: "mine")]
        #expect(last(sentAgain, .started(.failure(Self.lost)), Self.no, .run(.success(theirs)), .terminals(.success(own)))
            == .done(.running(ProjectRunning(run: theirs, terminals: own, startedHere: true))))
        // It ended already: only the terminals' label tells whose it was.
        let over = Self.run("new", .ended, slots: ["s1", "s2"])
        func ended(_ label: String) -> [Step] {
            let list = [Self.member("s1", of: "new", label: label, .exited(code: 0))]
            return steps(sentAgain, .started(.failure(Self.lost)), Self.no, .run(.success(over)), .terminals(.success(list)), .waited, .run(.success(over)))
        }
        #expect(ended("mine").suffix(2) == [.ask(.run), .done(.startedAndEnded(over))])
        #expect(steps(sentAgain, .started(.failure(Self.lost)), Self.no, .run(.success(over)),
                      .terminals(.success([Self.member("s1", of: "new", label: "theirs", .exited(code: 0))])), .run(.success(over))).suffix(2)
            == [.ask(.run), .done(.unclear(Self.lost))])
    }

    @Test func notLostLooksAgain() {
        #expect(last(sentAgain, .started(.failure(Self.notLost))) == .done(.startOver))
        // After a lost answer the first copy can be why.
        let over = Self.run("new", .ended, slots: ["s1"])
        #expect(steps(sentAgain, .started(.failure(Self.lost)), .mayRepeat(true), .started(.failure(Self.notLost)), .run(.success(over)),
                      .terminals(.success([Self.member("s1", of: "new", label: "mine", .exited(code: 0))])), .waited, .run(.success(over))).suffix(5)
            == [.ask(.run), .ask(.terminals), .ask(.wait), .ask(.run), .done(.startedAndEnded(over))])
    }

    /// Terminals that run without a run: an adoption would need a definition.
    @Test func aStartFromTheArrangementNeverAdopts() {
        #expect(steps(sentAgain, .started(.failure(Self.running)), .terminals(.success([Self.terminal("t")]))) == [.ask(.terminals), .done(.startOver)])
        #expect(last(sentAgain, .started(.failure(Self.lost)), Self.no, Self.lostRun, .terminals(.success([Self.terminal("t")]))) == .done(.unclear(nil)))
        #expect(last(sentAgain, .started(.failure(Self.interrupted)), .terminals(.success([]))) == .done(.interrupted))
        #expect(last(sentAgain, .started(.failure(Self.interrupted)), .terminals(.success([Self.terminal("t")]))) == .done(.unclear(nil)))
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
        /// The server said just now that it knows the start by its id.
        var mayRepeat = false
        /// It was sent again for that.
        var isKnown = false
        /// A start was sent and its answer was lost.
        var isOpen = false
        /// The server said that it failed inside.
        var hasFailed = false
        /// Since the last start was sent, something showed that the Project runs, ran, or may run.
        var hasSign = false
        var adopted = false
        /// How often it looked again for a start's run.
        var polls = 0
        /// The newest answers say that nothing runs.
        var runIsOver = false, listIsEmpty = false
        /// What is asked next, and what can be read of the state: they only keep the search fast.
        var next = 0, startsSent = 0
        var isStartOpen = false, hasKeptAnswer = false
        var runBefore: String?
    }

    /// `#expect` takes too long where a search passes a hundred thousand times.
    static func hold(_ isTrue: Bool, _ what: @autoclosure () -> String = "", line: Int = #line) {
        guard !isTrue else { return }
        Issue.record("\(what())", sourceLocation: SourceLocation(fileID: #fileID, filePath: #filePath, line: line, column: 1))
    }

    private static func index(_ step: Step) -> Int {
        guard case .ask(let question) = step else { return 0 }
        return switch question {
        case .run: 1
        case .terminals: 2
        case .start: 3
        case .mayRepeat: 4
        case .adopt(let own): own ? 5 : 6
        case .join: 7
        case .wait: 8
        }
    }

    private static func answers(to question: Step.Question, knows: Bool) -> [Answer] {
        let errors = [lost, State.noAnswer, unreachable, old, notFound, notPermitted, running, commands, nothingToAdopt, interrupted, .helperTooOld, refused("a new code", "a new reason"),
                      refused(BelfryErrorCode.internal), refused(BelfryErrorCode.limitReached), .helperNotConnected]
        let states: [RunState] = [.running, .ending, .ended, .lost, .unknown("paused")]
        let runs = states.flatMap { state in [run("old", state), run("new", state, slots: ["s1"]), run("new", state, slots: ["x"])] }
        switch question {
        case .run:
            return runs.map { .run(.success($0)) } + [.run(.success(run("new", .ended, project: "x")))] + errors.map { .run(.failure($0)) }
        case .terminals:
            let lists = [[], [terminal("t", labels: [:])], [terminal("t")], [terminal("t", .exited(code: 0))], [copied], [terminal("t"), copied],
                         [dying], [dying, terminal("t")], [terminal("t", .unknown("paused"))], [terminal("t", labels: mine)], [terminal("t", .exited(code: 0), labels: mine)],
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
        case .mayRepeat:
            return knows ? [no, .mayRepeat(nil), may] : [no]
        }
    }

    /// Every state that any order of answers leads to, with what was seen on the way.
    @Test(arguments: [false, true])
    func noPathStartsMoreThanTwiceOrAfterASignOfTheProject(knows: Bool) {
        var visited: [Seen: [(State, Step)]] = [:]
        var stack: [(state: State, step: Step, seen: Seen, isStart: Bool, depth: Int)] = [
            (look.0, look.1, Seen(), false, 0), (adopting.0, adopting.1, Seen(), false, 0), (sent.0, sent.1, Seen(), true, 0),
        ]
        var repeats = 0, outcomes = 0
        var ended: Set<String> = []
        var known: [Int: [Answer]] = [:]
        func answers(to question: Step.Question) -> [Answer] {
            let index = Self.index(.ask(question))
            if let answers = known[index] { return answers }
            let answers = Self.answers(to: question, knows: knows)
            known[index] = answers
            return answers
        }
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
                // The server's answer to the id: nothing was started for it.
                case .startOver where knows && seen.starts > 1: break
                case .refused where seen.hasFailed: Self.hold(seen.runIsOver && seen.listIsEmpty && !seen.hasSign)
                case .failed, .startOver, .notRunning, .older, .cancelled, .refused, .limit, .mayNotStart, .noRuns, .helperTooOld, .unknownState:
                    // They say that nothing was started.
                    Self.hold(!seen.isOpen, "\(outcome)")
                default: break
                }
                if case .notRunning = outcome { Self.hold(!isStart && seen.runIsOver && seen.listIsEmpty) }
                // An end is an end, whatever led to it.
                var state = state
                for answer in ended.insert(outcome.logName).inserted ? answers(to: .run) : [.waited] {
                    guard case .done = state.next(answer) else {
                        Issue.record("goes on after \(outcome)")
                        return
                    }
                }
            case .ask(let question):
                if question == .start {
                    Self.hold(isStart)
                    seen.starts += 1
                    Self.hold(seen.starts <= (seen.isKnown ? 1 + State.mostRepeats : 2) && !seen.adopted && !seen.hasSign)
                    if seen.starts > 1, !seen.mayRepeat {
                        Self.hold(!seen.isKnown)
                        repeats += 1
                        Self.hold(seen.isOpen && !seen.hasFailed && seen.runIsOver && seen.listIsEmpty)
                    }
                }
                if case .adopt = question { seen.adopted = true }
                // The copies between the second and the last one differ only in their number.
                // So do the polls between the second and the last one: only what leads to the next one is tried there.
                let isInBetween = (2..<State.mostPolls).contains(seen.polls)
                let tried: [Answer] = switch question {
                case .start where (3...State.mostRepeats).contains(state.startsSent): [.started(.failure(Self.lost))]
                case .run where isInBetween: [.run(.failure(Self.notFound))]
                case .terminals where isInBetween: [.terminals(.success([Self.terminal("mine", labels: Self.mine)]))]
                default: answers(to: question)
                }
                for answer in tried {
                    var next = state, after = seen
                    after.mayRepeat = if case .mayRepeat(true) = answer { true } else { false }
                    if after.mayRepeat { after.isKnown = true }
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
                        if error.leavesOutcomeOpen || (seen.isOpen && (error == Self.unreachable || error == .helperNotConnected)) { after.isOpen = true } else { after.hasSign = true }
                        after.hasFailed = error == Self.refused(BelfryErrorCode.internal)
                    case .started(.success): if question == .start { after.hasSign = true }
                    default: break
                    }
                    let following = next.next(answer)
                    if question == .wait, following == .ask(.run) { after.polls += 1 }
                    if case .ask(.adopt) = following { after.polls = 0 }
                    (after.next, after.startsSent, after.runBefore) = (Self.index(following), next.startsSent, next.runBefore)
                    (after.isStartOpen, after.hasKeptAnswer) = (next.isStartOpen, next.hasKeptAnswer)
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
