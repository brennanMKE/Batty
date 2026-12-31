// RunRestoreCheckTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// What a Session of a running Project does with its server's answers after a relaunch (#1132).
@MainActor
struct RunRestoreCheckTests {
    private typealias Check = RunRestoreCheck
    private typealias Rules = RunMemberControlFixtures

    private static let project = RunningProjectFixtures.projectID.uuidString.lowercased()

    private static func info(_ id: String, run: String? = "r1", slot: String? = nil, state: TerminalState = .running, key: String = Rules.myKey, creatorOnly: Bool = false) -> TerminalInfo {
        var labels = ["batty.project": project]
        labels["belfry.run"] = run
        labels["belfry.slot"] = slot
        return TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, state: state,
                            creator: .device(name: "Mac", keyHash: key), labels: labels, controllerPolicy: creatorOnly ? .creatorOnly : .any)
    }

    private static func slot(_ id: String, _ state: RunSlotState = .running, visible: Bool = true) -> RunSlot {
        RunSlot(slot: "s-\(id)", terminal: visible ? id : nil, state: state, visible: visible)
    }

    /// A Session of run `r1` with `a` and `b`, both of which run.
    private func check(_ found: Check.Found?, change: (inout Check) -> Void = { _ in }) -> Check.Result {
        var check = Check(
            projectID: Self.project, runID: "r1", shown: ["a", "b"], shownAnywhere: ["a", "b"], closed: [], terminals: [Self.info("a"), Self.info("b")],
            found: found, rights: .init(keyHash: Rules.myKey, permissions: [.controlOwn]))
        change(&check)
        return check.result
    }

    private func ended(_ check: inout Check) { check.terminals = [Self.info("a", state: .exited(code: 1))] }

    @Test func everyAnswerHasOneResult() {
        let both = [Self.slot("a"), Self.slot("b")]
        // As it was: nothing more is asked.
        #expect(check(.init(id: "r1", state: .running)) == .runs(runID: "r1", adding: []))
        #expect(check(.init(id: "r1", state: .running, slots: both)) == .runs(runID: "r1", adding: []))
        // One more.
        let more: (inout Check) -> Void = { $0.terminals.append(Self.info("c", slot: "s-c")) }
        #expect(check(.init(id: "r1", state: .running), change: more) == .askRun)
        #expect(check(.init(id: "r1", state: .running, slots: both + [Self.slot("c")]), change: more) == .runs(runID: "r1", adding: [Self.slot("c")]))
        // It ended.
        for state in [RunState.ended, .lost] {
            #expect(check(.init(id: "r1", state: state), change: ended) == .over(startedAgain: false, isLost: state == .lost))
            #expect(check(.init(id: "r2", state: state), change: ended) == .over(startedAgain: false, isLost: state == .lost))
        }
        #expect(check(nil, change: ended) == .over(startedAgain: false))
        #expect(check(.init(id: "r2", state: .running), change: ended) == .askRun)
        #expect(check(.init(id: "r2", state: .running, slots: [Self.slot("x")]), change: ended) == .over(startedAgain: true))
        // The server lost the run.
        #expect(check(nil) == .askTerminals)
        #expect(check(nil) { $0.isListFresh = true } == .noRun)
    }

    @Test func anotherRunWithOurTerminalsIsTheSameProject() {
        let found = Check.Found(id: "r2", state: .running, slots: [Self.slot("b"), Self.slot("n")])
        let relabelled: (inout Check) -> Void = { $0.terminals = [Self.info("a", state: .exited(code: 0)), Self.info("b", run: "r2")] }
        #expect(check(found, change: relabelled) == .runs(runID: "r2", adding: [Self.slot("n")]))
        // Also when the user had closed the only one that it has.
        #expect(check(found) { relabelled(&$0); $0.shown = ["a"]; $0.shownAnywhere = ["a"]; $0.closed = ["b"] } == .runs(runID: "r2", adding: [Self.slot("n")]))
        // One that it lacks joins it first.
        #expect(check(found) == .join(["a"]))
        // Ours can be behind a place that this Mac may not see.
        #expect(check(.init(id: "r2", state: .running, slots: [Self.slot("x", visible: false)]), change: ended) == .unknown)
    }

    @Test func aRunningTerminalNeverMeansOver() {
        for state in [TerminalState.running, .unknown("paused")] {
            for found in [nil, .init(id: "r1", state: .ended), .init(id: "r1", state: .lost), .init(id: "r2", state: .running, slots: [Self.slot("x")])] as [Check.Found?] {
                #expect(check(found) { $0.terminals = [Self.info("a", state: state)] } == .askTerminals)
                // The server says that their run is over, and not that it lost it: they are being ended.
                let isEnding = found?.state == .ended || found?.id == "r2"
                #expect(check(found) { $0.terminals = [Self.info("a", state: state)]; $0.isListFresh = true } == (isEnding ? .later : .noRun))
                // One of them has another run's label or none, so it isn't.
                for run in ["r0", nil] {
                    #expect(check(found) { $0.terminals = [Self.info("a", state: state), Self.info("b", run: run)]; $0.isListFresh = true } == .noRun)
                }
            }
        }
        // One of another Project, or of none, says nothing.
        #expect(check(nil) { $0.terminals = [Self.info("z")] } == .over(startedAgain: false))
    }

    @Test func anUnknownStateWaits() {
        for state in [RunState.ending, .unknown("paused")] {
            for id in ["r1", "r2"] {
                #expect(check(.init(id: id, state: state)) == .later)
                #expect(check(.init(id: id, state: state), change: ended) == .later)
                #expect(check(.init(id: id, state: state)) { $0.runID = nil } == .later)
            }
        }
        // Without the right to see all runs, none doesn't mean that there is none.
        #expect(check(nil) { ended(&$0); $0.rights = nil } == .later)
        #expect(check(nil) { ended(&$0); $0.rights?.permissions = [.observeOthers] } == .unknown)
    }

    @Test func onlyWhatThisMacMayControlJoins() {
        func joins(_ terminal: TerminalInfo, _ change: (inout Check) -> Void = { _ in }) -> Bool {
            let found = Check.Found(id: "r1", state: .running, slots: [Self.slot("a"), Self.slot("b")])
            let result = check(found) { $0.terminals.append(terminal); change(&$0) }
            // Without the slots, only something to join is worth the question.
            let first = check(.init(id: "r1", state: .running)) { $0.terminals.append(terminal); change(&$0) }
            #expect(first == (result == .join([terminal.id]) ? .askRun : .runs(runID: "r1", adding: [])))
            return result == .join([terminal.id])
        }
        #expect(joins(Self.info("o", run: nil)))
        // What an earlier run left is being ended. A Tab of this Session keeps its place.
        #expect(!joins(Self.info("o", run: "old")))
        #expect(joins(Self.info("o", run: "old")) { $0.shown.insert("o") })
        // Its own create adds it.
        #expect(!joins(Self.info("o", slot: "s-o")) { $0.pendingSlots = ["s-o"] })
        #expect(!joins(Self.info("o", run: nil, state: .exited(code: 0))))
        #expect(!joins(Self.info("o", run: nil)) { $0.rights?.permissions = [.observeOthers] })
        #expect(!joins(Self.info("o", run: nil)) { $0.closed = ["o"] })
        #expect(!joins(Self.info("o", run: nil)) { $0.closed = nil })
        #expect(!joins(Self.info("o", run: nil)) { $0.refused = ["o"] })
        let others = Self.info("o", run: nil, key: Rules.otherKey)
        #expect(!joins(others))
        #expect(joins(others) { $0.rights?.permissions = [.controlOwn, .controlOthers] })
        #expect(!joins(Self.info("o", run: nil, key: Rules.otherKey, creatorOnly: true)) { $0.rights?.permissions = [.controlOwn, .controlOthers] })
        // A program on the server copied the label.
        var copied = Self.info("o", run: nil)
        copied.creator = .local(client: "belfry")
        #expect(!joins(copied) { $0.rights?.permissions = [.controlOwn, .controlOthers] })
    }

    @Test func whatAnEarlierRunLeftDoesNotJoin() {
        let left = [Self.info("x", run: "r0"), Self.info("y", run: "r0")]
        // Not even worth a question.
        #expect(check(.init(id: "r1", state: .running)) { $0.terminals += left } == .runs(runID: "r1", adding: []))
        let found = Check.Found(id: "r1", state: .running, slots: [Self.slot("a"), Self.slot("b"), Self.slot("n")])
        #expect(check(found) { $0.terminals += left } == .runs(runID: "r1", adding: [Self.slot("n")]))
        #expect(check(found) { $0.terminals += left + [Self.info("older", run: nil)] } == .join(["older"]))
    }

    @Test func onlyWhatIsNewIsAdded() {
        let found = Check.Found(id: "r1", state: .running, slots: [
            Self.slot("a"), Self.slot("b"), Self.slot("c"), Self.slot("c"), Self.slot("closed"), Self.slot("elsewhere"), Self.slot("dead", .exited), Self.slot("lost", .lost),
            RunSlot(slot: "s-empty", state: .empty), Self.slot("odd", .unknown("x")), Self.slot("hidden", visible: false), Self.slot("mine"), Self.slot("early"),
        ])
        let change: (inout Check) -> Void = {
            $0.closed = ["closed", "s-early"]
            $0.shownAnywhere.insert("elsewhere")
            $0.pendingSlots = ["s-mine"]
        }
        #expect(check(found, change: change) == .runs(runID: "r1", adding: [Self.slot("c")]))
        #expect(check(found) { change(&$0); $0.closed = nil } == .runs(runID: "r1", adding: []))
    }

    @Test func aSessionWithoutARunTakesOnlyOneWithItsTerminal() {
        let none: (inout Check) -> Void = { $0.runID = nil; $0.closed = nil }
        #expect(check(.init(id: "r1", state: .running), change: none) == .askRun)
        #expect(check(.init(id: "r1", state: .running, slots: [Self.slot("b"), Self.slot("n")]), change: none) == .runs(runID: "r1", adding: []))
        #expect(check(.init(id: "r1", state: .running, slots: [Self.slot("n")]), change: none) == .unknown)
        for found in [nil, .init(id: "r1", state: .ended), .init(id: "r1", state: .lost)] as [Check.Found?] {
            #expect(check(found, change: none) == .unknown)
        }
    }
}
