// ProjectRunEndStepTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The rules of End Project (#1022), one answer at a time.
struct ProjectRunEndStepTests {
    private typealias State = ProjectRunEndState
    private typealias Step = ProjectRunEndStep
    private typealias Answer = ProjectRunEndStep.Answer
    private typealias Open = ProjectRunOpenStepTests

    private static func run(_ id: String = "run", _ state: RunState = .running, revision: UInt64 = 1, _ terminals: String...) -> RunStatus {
        var run = Open.run(id, state, slots: terminals)
        run.membersRevision = revision
        return run
    }

    private static func summary(_ id: String = "run", revision: UInt64 = 1, rows terminals: [String] = ["a", "b"], staying: [String] = [], hidden: Int = 0) -> ProjectEndSummary {
        ProjectEndSummary(project: "Batty", server: "cameron", runID: id, revision: revision, rows: terminals.map { .init(id: "t-\($0)", slot: $0, name: $0.uppercased()) },
                          staying: staying.map { .init(terminal: "t-\($0)", slot: $0, name: $0.uppercased()) }, hidden: hidden)
    }

    private static func looked(_ summary: ProjectEndSummary) -> Answer { .looked(.running(ProjectRunning(run: run(summary.runID), terminals: [])), summary) }

    private static func response(_ state: RunState = .ended, ended: [String] = ["a", "b"], refused: [String] = [], code: String = BelfryErrorCode.notPermitted) -> RunEndResponse {
        RunEndResponse(state: state, membersRevision: 1, results: ended.map { RunEndResult(slot: $0, terminal: "t-\($0)", outcome: RunEndResult.ended) }
            + refused.map { RunEndResult(slot: $0, terminal: "t-\($0)", outcome: RunEndResult.refused, error: ErrorBody(error: "", code: code)) }, remaining: refused)
    }

    private static func all(_ names: [String] = ["a", "b"]) -> ProjectRunEnded {
        ProjectRunEnded(runID: "run", terminals: Dictionary(uniqueKeysWithValues: names.map { ("t-\($0)", $0.uppercased()) }))
    }

    private func steps(_ answers: [Answer]) -> [Step] {
        var state = State.begin().0
        return answers.map { state.next($0) }
    }

    /// Up to the End.
    private static func sent(_ shown: ProjectEndSummary = summary()) -> [Answer] {
        [looked(shown), .confirmed(true), looked(shown), .run(.success(run(shown.runID, .running, revision: shown.revision)))]
    }

    private static let lost = Answer.ended(.failure(Open.lost))
    private static let otherRun = Answer.ended(.failure(Open.refused(BelfryErrorCode.conflict, "otherRun")))

    @Test func oneConfirmationSendsOneEnd() {
        #expect(State.begin().1 == .ask(.look))
        #expect(steps(Self.sent() + [.ended(.success(Self.response()))])
            == [.ask(.confirm(.asked)), .ask(.look), .ask(.check), .ask(.end(run: "run", revision: 1)), .done(.ended(Self.all()))])
        #expect(steps([Self.looked(Self.summary()), .confirmed(false)]).last == .done(.cancelled))
    }

    @Test func nothingIsSentWithoutALookRightBefore() {
        let changed: [ProjectEndSummary] = [Self.summary("new"), Self.summary(revision: 2), Self.summary(rows: ["a", "b", "c"])]
        for now in changed { #expect(steps([Self.looked(Self.summary()), .confirmed(true), Self.looked(now)]).last == .ask(.confirm(.changed)), "\(now)") }
        // It ends less than was shown.
        #expect(steps([Self.looked(Self.summary()), .confirmed(true), Self.looked(Self.summary(rows: ["a"]))]).last == .ask(.check))
        // And the read right before the End.
        for now in [Self.run("new"), Self.run(revision: 2), Self.run("run", .ending), Self.run("run", .ended)] {
            #expect(steps([Self.looked(Self.summary()), .confirmed(true), Self.looked(Self.summary()), .run(.success(now))]).last == .ask(.look), "\(now)")
        }
        #expect(steps([Self.looked(Self.summary()), .confirmed(true), Self.looked(Self.summary()), .run(.failure(Open.lost))]).last == .done(.failed(.failed(Open.lost))))
    }

    /// The question can be up for long, and it named nobody then.
    @Test func whoBeganToUseATerminalMeanwhileIsAskedAbout() {
        let shown = Self.summary()
        func after(_ change: (inout ProjectEndSummary.Row) -> Void, from before: ProjectEndSummary = shown) -> Step? {
            var now = before
            change(&now.rows[1])
            return steps([Self.looked(before), .confirmed(true), Self.looked(now)]).last
        }
        #expect(after { $0.isAgent = true } == .ask(.confirm(.changed)) && after { $0.controller = "MacBook" } == .ask(.confirm(.changed)))
        // The user said End about these.
        #expect(after { ($0.activity, $0.otherViewers) = (.running("top"), 2) } == .ask(.check))
        var used = shown
        (used.rows[1].isAgent, used.rows[1].controller) = (true, "MacBook")
        #expect(after({ ($0.isAgent, $0.controller) = (false, nil) }, from: used) == .ask(.check) && after({ $0.controller = "iMac" }, from: used) == .ask(.confirm(.changed)))
    }

    /// Another Mac ended it between the last read and this End. They may still be going.
    @Test func anEndOfWhatWasOverWaitsForAllOfThem() {
        #expect(steps(Self.sent() + [.ended(.success(Self.response(ended: [])))]).last == .done(.ended(Self.all())))
    }

    @Test func aRunWithoutTerminalsIsOver() {
        let empty = Self.summary(rows: [])
        #expect(steps([Self.looked(empty)]) == [.done(.notRunning)])
        #expect(steps(Self.sent() + [Self.lost, .run(.success(Self.run("run", .running, revision: 1, "a", "b"))), Self.looked(empty)]).last == .done(.ended(Self.all())))
    }

    /// Each run starts at revision 1, so that alone would fit.
    @Test func anotherRunWithTheSameRevisionIsAskedAbout() {
        let answers = [Self.looked(Self.summary()), .confirmed(true), Self.looked(Self.summary()), .run(.success(Self.run("new"))), Self.looked(Self.summary("new"))]
        #expect(steps(answers).suffix(2) == [.ask(.look), .ask(.confirm(.changed))])
    }

    @Test func aRefusalIsAskedAboutAgain() {
        for reason in [RunRefusal.Reason.members, RunRefusal.Reason.notRunning] {
            #expect(steps(Self.sent() + [.ended(.failure(Open.refused(BelfryErrorCode.conflict, reason))), Self.looked(Self.summary())]).suffix(2)
                == [.ask(.look), .ask(.confirm(.changed))], "also when the look is as before: one End for each confirmation")
        }
    }

    /// It was started again after Batty's last read. Nothing was ended.
    @Test func anotherRunAtTheServerIsAskedAbout() {
        #expect(steps(Self.sent() + [Self.otherRun, Self.looked(Self.summary("new"))]).suffix(2) == [.ask(.look), .ask(.confirm(.changed))])
        #expect(steps(Self.sent() + [Self.otherRun, .looked(.notRunning(isLost: false), nil)]).last == .done(.notRunning))
    }

    @Test func otherRunAfterALostAnswerMeansItEnded() {
        let again = [Self.lost, .run(.success(Self.run("run", .running, revision: 1, "a", "b")))] + Self.sent()
        #expect(steps(Self.sent() + again + [Self.otherRun]).last == .done(.ended(Self.all())))
    }

    @Test func aLostAnswerIsReadNotRepeated() {
        for lost in [Open.lost, .belfry(.http(status: 500, message: "")), Open.refused(BelfryErrorCode.internal)] {
            #expect(steps(Self.sent() + [.ended(.failure(lost))]).last == .ask(.read))
        }
        func after(_ answers: Answer..., staying: [String] = []) -> [Step] { Array(steps(Self.sent(Self.summary(staying: staying)) + [Self.lost] + answers).dropFirst(5)) }
        let ended = Step.done(.ended(Self.all()))
        #expect(after(.run(.success(Self.run("run", .ended)))) == [ended] && after(.run(.success(Self.run("run", .lost)))) == [ended])
        #expect(after(.run(.success(Self.run("new", .running, "a")))) == [ended] && after(.run(.failure(Open.notFound))) == [ended])
        #expect(after(.run(.success(Self.run("run", .ending, "a"))), .waited, .run(.success(Self.run("run", .ended)))) == [.ask(.wait), .ask(.read), ended])
        // It runs, all of it: asked again, and a second End only after a second yes.
        let runs = Answer.run(.success(Self.run("run", .running, revision: 1, "a", "b")))
        #expect(after(runs, Self.looked(Self.summary()), .confirmed(true), Self.looked(Self.summary()), .run(.success(Self.run())))
            == [.ask(.look), .ask(.confirm(.unanswered)), .ask(.look), .ask(.check), .ask(.end(run: "run", revision: 1))])
        // Some stay by right, so the others may just need their moment.
        let some = Answer.run(.success(Self.run("run", .running, revision: 1, "a", "b", "c")))
        #expect(after(some, .waited, .run(.success(Self.run("run", .running, revision: 1, "c"))), Self.looked(Self.summary(rows: [], staying: ["c"])), staying: ["c"])
            == [.ask(.wait), .ask(.read), .ask(.look), .done(.partly(Self.all(), .init(count: 1, names: ["C"], mayNotEnd: true, terminals: ["t-c"])))])
        // While they go, the server has them without a run.
        #expect(after(runs, .looked(.older([]), nil)).last == ended && after(runs, .looked(.notRunning(isLost: false), nil)).last == ended)
        #expect(after(runs, Self.looked(Self.summary("new"))).last == ended)
    }

    @Test func aServerThatStaysAwayIsGivenUp() {
        var state = State.begin().0, reads = 0
        for answer in Self.sent() + [Self.lost] { _ = state.next(answer) }
        var step = Step.ask(.read)
        while case .ask(let question) = step {
            if question == .read { reads += 1 }
            step = state.next(question == .read ? .run(.failure(Open.unreachable)) : .waited)
        }
        #expect(step == .done(.unclear) && reads == 10 && state.endsSent == 1)
    }

    /// Nothing that follows an End without an answer may say that nothing was ended.
    @Test func afterALostEndNothingIsPromised() {
        let asked = Self.sent() + [Self.lost, .run(.success(Self.run("run", .running, revision: 1, "a", "b")))]
        let looks: [ProjectRunOutcome] = [.failed(Open.unreachable), .noRuns, .helperTooOld, .unknownState, .refused(RunRefusal(error: "", code: "x"))]
        for look in looks { #expect(steps(asked + [.looked(look, nil)]).last == .done(.unclear), "\(look)") }
        let again = asked + Self.sent()
        for error in [Open.unreachable, .notPaired(pin: "")] { #expect(steps(again + [.ended(.failure(error))]).last == .done(.unclear)) }
        #expect(steps(again.dropLast() + [.run(.failure(Open.unreachable))]).last == .done(.unclear))
        #expect(steps(again + [.ended(.success(Self.response()))]).last == .done(.ended(Self.all())))
    }

    @Test func whatStaysIsNamed() {
        let shown = Self.summary(staying: ["c"], hidden: 1)
        func outcome(_ response: RunEndResponse) -> Step? { steps(Self.sent(shown) + [.ended(.success(response))]).last }
        #expect(outcome(Self.response(.running, refused: ["c", "x"])) == .done(.partly(Self.all(), .init(count: 2, names: ["C"], mayNotEnd: true, terminals: ["t-c"]))))
        #expect(outcome(Self.response(.running, ended: ["a"], refused: ["b", "c"], code: BelfryErrorCode.internal))
            == .done(.partly(Self.all(["a"]), .init(count: 2, names: ["B", "C"], mayNotEnd: false, terminals: ["t-b", "t-c"]))))
        // Neither ended nor anything left isn't an end.
        #expect(outcome(Self.response(.running)) == .ask(.read))
        #expect(steps([Self.looked(Self.summary(rows: [], staying: ["c"]))]) == [.done(.mayNotEnd)])
    }

    @Test func everyOutcomeSaysWhatHappened() {
        func text(_ outcome: ProjectRunEndOutcome) -> String? { ProjectRunProblem.ofEnd(outcome, project: "Batty", server: "cameron").map { "\($0.title) | \($0.text) | \($0.step)" } }
        #expect(text(.ended(Self.all())) == nil && text(.cancelled) == nil)
        let looks: [(ProjectRunOutcome, String)] = [
            (.notRunning(isLost: true), "\u{201C}Batty\u{201D} isn't running on cameron any more. | Nothing was ended. | none"),
            (.failed(Open.unreachable), "Can't reach cameron. | Nothing was ended. | tryAgain"),
            (.older([]), "\u{201C}Batty\u{201D} can't be ended as a whole on cameron. | End its terminals one by one in Remote Terminals, or open the Project first. | none"),
            (.ending, "cameron is still ending this Project. | Try again in a moment. | tryAgain"),
            (.helperTooOld, "\(RemoteTerminalError(.helperTooOld, operation: .runs, serverName: "cameron").message) | Nothing was ended. | none"),
            (.unknownState, "This version of Batty doesn't understand what cameron says about this Project. | Nothing was ended. Update Batty, then try again. | none"),
        ]
        for (look, expected) in looks {
            guard case .done(let outcome)? = steps([.looked(look, nil)]).last else {
                Issue.record("\(look) goes on")
                continue
            }
            #expect(text(outcome) == expected)
        }
        #expect(text(.mayNotEnd) == "cameron doesn't let this Mac end this Project's terminals. | Nothing was ended. You can change that in Belfry on cameron, under Devices. | none")
        #expect(text(.unclear) == "Batty got no clear answer from cameron, so the Project may have ended there. | Nothing more was sent. Look again when cameron answers. | none")
        #expect(text(.failed(.startOver)) == "\u{201C}Batty\u{201D} keeps changing on cameron. | Nothing was ended. | tryAgain")
        func partly(_ count: Int, _ names: [String], _ mayNotEnd: Bool) -> String? { text(.partly(Self.all(), .init(count: count, names: names, mayNotEnd: mayNotEnd))) }
        #expect(partly(2, ["Deploy", "Logs"], true) == "2 terminals of \u{201C}Batty\u{201D} still run on cameron: Deploy, Logs. | cameron doesn't let this Mac end them. | none")
        #expect(partly(1, ["Deploy"], false) == "1 terminal of \u{201C}Batty\u{201D} still runs on cameron: Deploy. | cameron couldn't end it. | none")
        #expect(partly(1, [], true) == "1 terminal of \u{201C}Batty\u{201D} still runs on cameron. | cameron doesn't let this Mac end it. | none")
        #expect(partly(2, [], false) == "2 terminals of \u{201C}Batty\u{201D} still run on cameron. | cameron couldn't end them. | none")
        let one = ProjectRunProblem.notEndedYet(["Logs"], server: "cameron"), two = ProjectRunProblem.notEndedYet(["Logs", "Shell"], server: "cameron")
        #expect(one.title == "\u{201C}Logs\u{201D} hasn't ended yet on cameron." && one.text == "cameron was told to end it. If it stays, look for it in Remote Terminals.")
        #expect(two.title == "\u{201C}Logs\u{201D}, \u{201C}Shell\u{201D} haven't ended yet on cameron." && two.text == "cameron was told to end them. If they stay, look for them in Remote Terminals.")
    }

    /// Every order of answers up to nine steps: at most one End for each yes, always of what was
    /// shown last, and it ends or asks, whatever comes.
    @Test func noOrderOfAnswersSendsAnEndTwice() {
        let looks: [Answer] = [Self.looked(Self.summary()), Self.looked(Self.summary("new")), Self.looked(Self.summary(revision: 2)), Self.looked(Self.summary(rows: ["a", "b", "c"])),
                               .looked(.notRunning(isLost: false), nil)]
        let runs: [Answer] = [.run(.success(Self.run("run", .running, revision: 1, "a", "b"))), .run(.success(Self.run("new"))), .run(.success(Self.run("run", .ended))), .run(.failure(Open.lost))]
        let ends: [Answer] = [.ended(.success(Self.response())), Self.lost, .ended(.failure(Open.refused(BelfryErrorCode.conflict, RunRefusal.Reason.members))), Self.otherRun]
        var orders = 0
        func go(_ state: State, _ step: Step, depth: Int, yes: Int, ends sent: Int, shown: ProjectEndSummary?) {
            guard case .ask(let question) = step, depth > 0 else {
                orders += 1
                return
            }
            var (yes, sent, shown) = (yes, sent, shown)
            let answers: [Answer]
            switch question {
            case .look: answers = looks
            case .confirm:
                shown = state.shown
                answers = [.confirmed(true)]
                yes += 1
            case .check, .read: answers = runs
            case .wait: answers = [.waited]
            case .end(let run, let revision):
                sent += 1
                answers = ends
                if sent > yes || revision != shown?.revision || run != shown?.runID { Issue.record("an End without a yes for it") }
            }
            for answer in answers {
                var next = state
                let step = next.next(answer)
                go(next, step, depth: depth - 1, yes: yes, ends: sent, shown: shown)
            }
        }
        let (state, step) = State.begin()
        go(state, step, depth: 11, yes: 0, ends: 0, shown: nil)
        #expect(orders > 1000)
    }
}
