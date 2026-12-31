// ProjectRunServerModelTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The rules of `ProjectRunOpenState` against a small model of Belfry's `RunStore`, in every order of
/// what can happen between two questions. `ProjectRunOpenStepTests` tries every answer, also ones that
/// no server gives; this knows what really ran, so it can count how often the commands did.
nonisolated struct ProjectRunServerModelTests {
    private typealias Fixture = ProjectRunOpenStepTests
    private typealias State = ProjectRunOpenState
    private typealias Step = ProjectRunOpenStep

    /// What one start made, or an older Batty.
    private struct Group: Hashable {
        enum Maker: Hashable { case mine, otherMac, olderBatty }
        var maker: Maker
        var isAlive = true
        /// False once the server dropped it from its list.
        var isListed = true
        /// The run whose label it carries. Only in a world with `ends`.
        var run: String?
        /// The server told it to end, and it still runs.
        var isEnding = false
    }

    private struct Run: Hashable {
        var id: String
        var members: [Int]
        var isLost = false
        /// Another Mac ended it. Its terminals can go on for a moment.
        var isEnded = false
    }

    /// Whether another Mac can end the run, and what a start of this server does with terminals that are being ended.
    private enum Ends: Hashable { case never, countAsRunning, areLeftOut }

    private enum Reply: Hashable { case started(Run), live(Run), busy, notStored, cutOff, interrupted, notLost }

    /// What the server knows of starts. All starts sent here have one id, unless they get new ones.
    private enum IDs: Hashable { case unknown, known, newForEachOpen, newForEachStart }

    /// A start sent here: not at the server yet, making its terminals, or done.
    private enum Flight: Hashable { case onTheWay, making(Int), done(Reply) }

    private struct World: Hashable {
        var groups: [Group] = []
        var run: Run?
        var flights: [Flight] = []
        var runs = 0
        /// How often the server typed the commands for a start sent here.
        var typed = 0
        /// A question here was answered when a start sent here could be seen in that answer.
        var couldBeSeen = false
        /// A start's terminals went, with every trace, before the server could store the run.
        var lostTrace = false
        var ids = IDs.unknown
        var ends = Ends.never
        /// Every start is `from: "arrangement"`: only for a lost run, and with that one's places.
        var isAgain = false
        /// The server can restart, or fail to store a run.
        var hasFaults = true
        /// The id of each flight, and what the server keeps for it.
        var flightIDs: [Int] = []
        var kept: [Int: Reply] = [:]

        /// A copy sent by the open with this number.
        mutating func send(open: Int) {
            if ids == .known {
                // Copies with one id are alike, so one other on its way stands for all of them.
                let others = flights.indices.filter { if case .done = flights[$0] { false } else { true } }
                let waiting = others.filter { flights[$0] == .onTheWay }.dropFirst()
                flights = others.filter { !waiting.contains($0) }.map { flights[$0] }
                flightIDs = flights.map { _ in 0 }
            }
            flights.append(.onTheWay)
            flightIDs.append(ids == .newForEachStart ? flights.count : ids == .newForEachOpen ? open : 0)
        }

        var isMaking: Bool { flights.contains { if case .making = $0 { true } else { false } } }
        var isRunning: Bool { run.map { run in !run.isEnded && run.members.contains { groups[$0].isAlive } } ?? false }
        var loose: [Int] {
            groups.indices.filter { index in
                groups[index].isAlive && !(run.map { !$0.isEnded && $0.members.contains(index) } ?? false) && !(ends == .areLeftOut && groups[index].isEnding)
            }
        }

        mutating func store(_ members: [Int]) -> Run {
            runs += 1
            let new = Run(id: "run\(runs)", members: members)
            run = new
            if ends != .never || isAgain { for index in members { groups[index].run = new.id } }
            return new
        }

        /// Everything that can happen next, one thing each.
        func events() -> [World] {
            var next: [World] = []
            func add(_ change: (inout World) -> Void) {
                var world = self
                change(&world)
                guard ids != .unknown else { return next.append(world) }
                for (index, id) in world.flightIDs.enumerated() where world.kept[id] == nil {
                    guard case .done(let reply) = world.flights[index] else { continue }
                    switch reply {
                    case .started, .live, .notStored: world.kept[id] = reply
                    // Written down before its terminals were made.
                    case .cutOff: world.kept[id] = .interrupted
                    case .busy, .interrupted, .notLost: break
                    }
                }
                next.append(world)
            }
            for (index, flight) in flights.enumerated() {
                switch flight {
                case .onTheWay where !isMaking:
                    if let reply = kept[flightIDs[index]] {
                        add { $0.flights[index] = .done(reply) }
                    } else if isRunning {
                        add { $0.flights[index] = .done(.live($0.run!)) }
                    } else if !loose.isEmpty {
                        add { $0.flights[index] = .done(.busy) }
                    } else if isAgain, run?.isLost != true {
                        add { $0.flights[index] = .done(.notLost) }
                    } else {
                        add {
                            $0.groups.append(Group(maker: .mine))
                            $0.typed += 1
                            $0.flights[index] = .making($0.groups.count - 1)
                        }
                    }
                case .making(let group):
                    add { $0.flights[index] = .done(.started($0.store([group]))) }
                    if hasFaults { add { $0.flights[index] = .done(.notStored) } }
                default: break
                }
            }
            for index in groups.indices where groups[index].isAlive { add { ($0.groups[index].isAlive, $0.groups[index].isEnding) = (false, false) } }
            if ends != .never, isRunning, !isMaking {
                add { world in
                    world.run?.isEnded = true
                    for index in world.run!.members where world.groups[index].isAlive { world.groups[index].isEnding = true }
                }
            }
            // Forgotten by a user, or pushed out by newer ended ones.
            for index in groups.indices where !groups[index].isAlive && groups[index].isListed {
                add {
                    $0.groups[index].isListed = false
                    if $0.groups[index].maker == .mine, !($0.run?.members.contains(index) ?? false) { $0.lostTrace = true }
                }
            }
            if groups.count < 4 {
                add { $0.groups.append(Group(maker: .olderBatty)) }
                if !isMaking, !isRunning, loose.isEmpty {
                    add {
                        $0.groups.append(Group(maker: .otherMac))
                        _ = $0.store([$0.groups.count - 1])
                    }
                }
            }
            if !groups.isEmpty, hasFaults {
                // The server restarts without a hand-off.
                add { world in
                    if world.isRunning { world.run?.isLost = true }
                    for index in world.groups.indices {
                        if world.groups[index].maker == .mine, !(world.run?.members.contains(index) ?? false) { world.lostTrace = true }
                        world.groups[index].isAlive = false
                        world.groups[index].isListed = false
                    }
                    world.flights = world.flights.map { if case .making = $0 { .done(.cutOff) } else { $0 } }
                }
            }
            return next
        }

        // MARK: What the server answers

        var status: Result<RunStatus, GatewayCallError> {
            guard let run else { return .failure(Fixture.notFound) }
            return .success(status(of: run, isRunning ? .running : run.isLost ? .lost : .ended))
        }

        func status(of run: Run, _ state: RunState = .running) -> RunStatus {
            var status = Self.noRun
            (status.id, status.state) = (run.id, state)
            status.slots = run.members.map { index in
                RunSlot(slot: groups[index].maker == .mine || (isAgain && groups[index].maker == .otherMac) ? "s1" : "x\(index)", terminal: "t\(index)",
                        state: groups[index].isAlive ? .running : .exited)
            }
            return status
        }

        var list: [TerminalInfo] {
            groups.indices.filter { groups[$0].isListed }.map { index in
                var terminal = groups[index].maker == .mine ? Self.mine : Self.other
                (terminal.id, terminal.state) = ("t\(index)", groups[index].isAlive ? .running : .exited(code: 0))
                if let run = groups[index].run { terminal.labels["belfry.run"] = run }
                return terminal
            }
        }

        // Copied, since a search asks for them a hundred thousand times.
        private static let noRun = Fixture.run("", .running)
        private static let mine = Fixture.terminal("", labels: Fixture.mine)
        private static let other = Fixture.terminal("")

        func answer(_ reply: Reply) -> Result<GatewayRunStarted, GatewayCallError> {
            switch reply {
            case .started(let run): .success(GatewayRunStarted(started: true, adopted: false, run: status(of: run), results: []))
            case .live(let run): .success(GatewayRunStarted(started: false, adopted: false, run: status(of: run), results: []))
            case .busy: .failure(Fixture.running)
            case .notStored: .failure(Fixture.refused(BelfryErrorCode.internal))
            case .cutOff: .failure(Fixture.lost)
            case .interrupted: .failure(Fixture.interrupted)
            case .notLost: .failure(Fixture.refused(BelfryErrorCode.conflict, RunRefusal.Reason.notLost))
            }
        }

        /// With the hash that no commands have. Nil while the server is busy with a start: it waits.
        mutating func adopt() -> Result<GatewayRunStarted, GatewayCallError>? {
            if isMaking { return nil }
            if isRunning { return answer(.live(run!)) }
            guard !loose.isEmpty else { return .failure(ends == .areLeftOut ? Fixture.nothingToAdopt : Fixture.commands) }
            _ = store(loose)
            return status.map { GatewayRunStarted(started: true, adopted: true, run: $0, results: []) }
        }
    }

    private struct Node: Hashable {
        var world: World
        var question: String
        var eventsLeft: Int
        /// The second start was sent although an answer could have shown the first one.
        var repeatedBlindly = false
        /// 2 once the user opened it again.
        var open = 1
        /// What the look before an adoption found.
        var found: Set<String> = []
    }

    private struct Totals {
        var outcomes: [String: Int] = [:]
        var repeats = 0, late = 0, traceless = 0, twice = 0, secondStarts = 0
        /// Adoptions that took a terminal that was being ended.
        var takenWhileEnding = 0
        /// Outcomes of a Start Again that took a run for its own, or for nobody's, and were wrong.
        var wrong = 0
        var firstWrong = ""
    }

    /// Tells the steps of one state apart. Writing out a whole step takes long.
    private static func name(_ step: Step) -> String {
        switch step {
        case .done(let outcome): outcome.logName
        case .ask(.run): "run"
        case .ask(.terminals): "terminals"
        case .ask(.start): "start"
        case .ask(.mayRepeat): "mayRepeat"
        case .ask(.adopt(let own)): own ? "adoptOwn" : "adopt"
        case .ask(.join(let id)): id
        case .ask(.wait): "wait"
        }
    }

    private func explore(_ begin: (State, Step), _ world: World, events: Int, untilTwice: Bool = false) throws -> Totals {
        var totals = Totals()
        var visited: [Node: [State]] = [:]
        var stack: [(state: State, step: Step, node: Node)] = [(begin.0, begin.1, Node(world: world, question: Self.name(begin.1), eventsLeft: events))]

        func isNew(_ node: Node, _ state: State) -> Bool {
            func add(to states: inout [State]) -> Bool {
                guard !states.contains(state) else { return false }
                states.append(state)
                return true
            }
            return add(to: &visited[node, default: []])
        }

        /// Whether what was sent can still run the commands twice.
        var settled: [World: Bool] = [:]
        func canRunTwice(_ world: World) -> Bool {
            if let known = settled[world] { return known }
            var worlds: Set<World> = [world]
            for _ in 0..<2 { for world in worlds { worlds.formUnion(world.events()) } }
            let twice = worlds.contains { $0.typed > 1 }
            settled[world] = twice
            return twice
        }

        func go(_ state: State, _ step: Step, _ world: World, _ from: Node) {
            var node = Node(world: world, question: Self.name(step), eventsLeft: from.eventsLeft, open: from.open, found: from.found)
            if case .ask(.join(let id)) = step { Fixture.hold(!world.groups.indices.contains { "t\($0)" == id && world.groups[$0].isEnding }, "\(world)") }
            if case .ask(.start) = step {
                totals.repeats += 1
                if world.ids == .unknown, world.couldBeSeen, !world.lostTrace, !world.isAgain || node.open == 1 { node.repeatedBlindly = true }
            }
            guard isNew(node, state) else { return }
            stack.append((state, step, node))
        }

        while let (state, step, popped) = stack.popLast() {
            var node = popped
            if untilTwice, totals.twice > 0 { break }
            Fixture.hold(!node.repeatedBlindly)
            // Once is right. Twice only as the issue says: see `everyWayToRunTwiceIsKnown`.
            guard case .ask(let question) = step else {
                guard case .done(let outcome) = step else { continue }
                totals.outcomes[outcome.logName, default: 0] += 1
                if node.world.isAgain {
                    if canRunTwice(node.world) { totals.twice += 1 }
                    if node.world.ids == .unknown {
                        var worlds: Set<World> = [node.world]
                        for _ in 0..<2 { for world in worlds { worlds.formUnion(world.events()) } }
                        totals.late += worlds.count { $0.typed > 1 && !$0.lostTrace }
                    }
                    if !isTrue(outcome, node.world, startsSent: state.startsSent, open: node.open) {
                        totals.wrong += 1
                        if totals.wrong == 1 { totals.firstWrong = "\(outcome.logName) \(node.world)" }
                    }
                    if state.startsSent > 0 {
                        guard node.open == 1, !ProjectRunOpener.isKnown(state, outcome, Fixture.again) else { continue }
                        var next = node
                        next.open = 2
                        let look = State.look(projectID: Fixture.project)
                        next.question = Self.name(look.1)
                        stack.append((look.0, look.1, next))
                    } else if case .notRunning(isLost: true) = outcome, state.runBefore == "run1" {
                        // Of any other run it is another start, which the user is asked about.
                        var kept = Fixture.again
                        kept.isRepeat = node.world.ids == .known
                        let begin = State.start(projectID: Fixture.project, runBefore: state.runBefore, kept)
                        totals.secondStarts += 1
                        go(begin.0, begin.1, node.world, node)
                    }
                    continue
                }
                if node.world.ends != .never {
                    Fixture.hold(node.world.typed == 0)
                    if case .older(let terminals) = outcome {
                        node.found = Set(terminals.map(\.id))
                        let adopt = State.adopt(projectID: Fixture.project, outlastsItsEnd: state.outlastsItsEnd)
                        go(adopt.0, adopt.1, node.world, node)
                    }
                    continue
                }
                if node.world.ids != .unknown {
                    if canRunTwice(node.world) { totals.twice += 1 }
                    if state.startsSent > 0 {
                        if node.world.ids == .known { check(outcome, node.world, open: node.open) }
                        // Once its outcome is known, the next open is another wish.
                        guard node.open == 1, !ProjectRunOpener.isKnown(state, outcome, Fixture.start) else { continue }
                        var again = node
                        again.open = 2
                        let look = State.look(projectID: Fixture.project)
                        again.question = Self.name(look.1)
                        stack.append((look.0, look.1, again))
                    } else if case .notRunning = outcome {
                        var kept = Fixture.start
                        kept.isRepeat = node.world.ids == .known
                        let begin = State.start(projectID: Fixture.project, runBefore: state.runBefore, kept)
                        totals.secondStarts += 1
                        go(begin.0, begin.1, node.world, node)
                    }
                    continue
                }
                check(outcome, node.world)
                var worlds: Set<World> = [node.world]
                // What was sent can still arrive.
                for _ in 0..<2 { for world in worlds { worlds.formUnion(world.events()) } }
                for world in worlds where world.typed > 1 { if world.lostTrace { totals.traceless += 1 } else { totals.late += 1 } }
                Fixture.hold(worlds.allSatisfy { $0.typed <= 2 })
                continue
            }
            var world = node.world
            let isSent = question != .start || node.question == "sent"
            if !isSent {
                world.send(open: node.open)
                var sent = node
                sent.world = world
                sent.question = "sent"
                stack.append((state, step, sent))
                continue
            }
            if node.eventsLeft > 0 {
                for next in world.events() {
                    var after = node
                    after.world = next
                    after.eventsLeft -= 1
                    guard isNew(after, state) else { continue }
                    stack.append((state, step, after))
                }
            }
            var answers: [(Step.Answer, World)] = []
            switch question {
            case .run:
                world.couldBeSeen = world.couldBeSeen || world.flights.contains { if case .done(.started) = $0 { true } else { false } }
                answers = [(.run(world.status), world), (.run(.failure(Fixture.lost)), world)]
            case .terminals:
                answers = [(.terminals(.failure(Fixture.lost)), world)]
                world.couldBeSeen = world.couldBeSeen || world.typed > 0
                answers.append((.terminals(.success(world.list)), world))
            case .start:
                answers = [(.started(.failure(Fixture.lost)), world)]
                // The copies between the second and the last one differ only in their number.
                if world.ids != .unknown, (3...State.mostRepeats).contains(state.startsSent) { break }
                answers.append((.started(.failure(State.noAnswer)), world))
                if case .done(let reply)? = world.flights.last { answers.append((.started(world.answer(reply)), world)) }
            case .adopt:
                let taken = world.isRunning ? [] : world.loose.filter { world.groups[$0].isEnding }
                if let answer = world.adopt() {
                    if !taken.isEmpty {
                        // Those that the look found have had their time. One of a run that began and
                        // ended after the look can't be told apart.
                        Fixture.hold(world.ends == .countAsRunning && (state.outlastsItsEnd || !taken.contains { node.found.contains("t\($0)") }), "\(world)")
                        totals.takenWhileEnding += 1
                    }
                    answers = [(.started(answer), world), (.started(.failure(Fixture.lost)), world)]
                } else {
                    answers = [(.started(.failure(State.noAnswer)), world)]
                }
            case .join(let id):
                if let index = world.groups.indices.first(where: { "t\($0)" == id }), world.groups[index].isAlive, world.isRunning {
                    var joined = world
                    joined.run!.members.append(index)
                    if joined.ends != .never { joined.groups[index].run = joined.run!.id }
                    answers = [(.joined(joined.status), joined)]
                }
                answers.append((.joined(.failure(Fixture.refused(BelfryErrorCode.conflict))), world))
            case .wait:
                answers = [(.waited, world)]
            case .mayRepeat:
                answers = world.ids == .unknown ? [(.mayRepeat(false), world)] : [(.mayRepeat(nil), world), (.mayRepeat(true), world)]
            }
            for (answer, world) in answers {
                var next = state
                let step = next.next(answer)
                go(next, step, world, node)
            }
        }
        return totals
    }

    /// Whether a Start Again tells the truth about its own terminals.
    private func isTrue(_ outcome: ProjectRunOutcome, _ world: World, startsSent: Int, open: Int) -> Bool {
        switch outcome {
        case .running(let running):
            !running.startedHere || running.run.slots.contains { slot in world.groups.indices.contains { "t\($0)" == slot.terminal && world.groups[$0].maker == .mine } }
        case .startedAndEnded, .interrupted: world.typed > 0 && !world.groups.contains { $0.maker == .mine && $0.isAlive }
        case .unclear, .watchOnly, .ending: true
        // The server said that it failed, and then showed nothing of it.
        case .refused: world.typed == 0 || world.lostTrace
        // Nothing of this open's start. An older server can't tell what became of the one before.
        default: startsSent == 0 || world.typed == 0 || (open == 2 && world.ids == .unknown)
        }
    }

    /// What the user is told is true.
    private func check(_ outcome: ProjectRunOutcome, _ world: World, open: Int = 1) {
        let mine = world.groups.filter { $0.maker == .mine }
        switch outcome {
        case .running(let running):
            Fixture.hold(running.startedHere == running.run.slots.contains { $0.slot == "s1" })
        case .startedAndEnded:
            Fixture.hold(world.typed > 0 && !mine.contains(where: \.isAlive), "\(world)")
        case .unclear, .watchOnly, .ending: break
        case .interrupted:
            Fixture.hold(world.typed > 0 && !mine.contains(where: \.isAlive), "\(world)")
        case .startOver where world.ids != .unknown:
            Fixture.hold(world.typed == 0, "\(world)")
        case .refused:
            // The server said that it failed, and then showed nothing of it.
            Fixture.hold((world.typed == 0 || world.lostTrace) && !mine.contains(where: \.isAlive), "\(world)")
        case _ where open == 2:
            // The first open's copies can still be on their way, and have the same id.
            Fixture.hold(world.typed == 0, "\(world)")
        default:
            Fixture.hold(world.typed == 0 && !world.flights.contains(.onTheWay) && !world.isMaking, "\(outcome) \(world)")
        }
    }

    private static let ended: World = {
        var world = World(groups: [Group(maker: .otherMac, isAlive: false)])
        _ = world.store([0])
        return world
    }()

    private static let older = World(groups: [Group(maker: .olderBatty)])

    @Test(arguments: 0..<3) func aLookAndAnAdoptionTypeNothing(world: Int) throws {
        let world = [World(), Self.ended, Self.older][world]
        for begin in [State.look(projectID: Fixture.project), State.adopt(projectID: Fixture.project)] {
            let totals = try explore(begin, world, events: 4)
            #expect(totals.repeats == 0 && totals.late == 0 && totals.outcomes.count > 3)
        }
    }

    /// Another Mac ends the Project, or starts it again, at any moment. A new run gets none of the
    /// terminals of the one before, except from an older server that still ends them after the wait.
    @Test(arguments: [false, true]) func terminalsThatAreBeingEndedGetIntoNoNewRun(leftOut: Bool) throws {
        var running = World(groups: [Group(maker: .otherMac)])
        running.ends = leftOut ? .areLeftOut : .countAsRunning
        _ = running.store([0])
        var ending = running
        ending.run?.isEnded = true
        ending.groups[0].isEnding = true
        for world in [running, ending] {
            let totals = try explore(State.look(projectID: Fixture.project), world, events: 3)
            #expect(totals.repeats == 0 && (totals.takenWhileEnding > 0) == !leftOut)
            #expect(Set(totals.outcomes.keys).isSuperset(of: ["not running", "1 terminals without a run"]) && (totals.outcomes["ending"] != nil) == leftOut)
        }
    }

    /// Two ways are left with a server that has no id for a start: the first one arrives only after
    /// the questions, or the server lost every trace of it before the run was stored. Both also need
    /// that everything the other start made has ended.
    @Test(arguments: [false, true]) func everyWayToRunTwiceIsKnown(ranBefore: Bool) throws {
        let begin = State.start(projectID: Fixture.project, runBefore: ranBefore ? "run1" : nil, Fixture.start)
        let totals = try explore(begin, ranBefore ? Self.ended : World(), events: 5)
        #expect(totals.repeats > 0 && totals.late > 0 && totals.traceless > 0)
        #expect(Set(totals.outcomes.keys).isSuperset(of: ["unclear", "started and ended", "start over"]))
    }

    private func world(_ ids: IDs, _ base: World = World()) -> World {
        var world = base
        world.ids = ids
        return world
    }

    /// A server that knows a start by its id, over two opens of the user.
    @Test(arguments: [false, true]) func withStartOnceNoCommandIsTypedTwice(ranBefore: Bool) throws {
        let begin = State.start(projectID: Fixture.project, runBefore: ranBefore ? "run1" : nil, Fixture.start)
        let totals = try explore(begin, world(.known, ranBefore ? Self.ended : World()), events: ranBefore ? 2 : 3)
        #expect(totals.twice == 0 && totals.repeats > 0 && totals.secondStarts > 0)
        if !ranBefore { #expect(Set(totals.outcomes.keys).isSuperset(of: ["unclear", "started and ended", "interrupted"])) }
    }

    // MARK: - Start Project Again

    /// "run1", another Mac's, was lost with the server's restart.
    private func lostWorld(_ ids: IDs, hasFaults: Bool = true) -> World {
        var world = World(groups: [Group(maker: .otherMac, isAlive: false, isListed: false)])
        world.isAgain = true
        _ = world.store([0])
        world.run?.isLost = true
        (world.ids, world.hasFaults) = (ids, hasFaults)
        return world
    }

    /// Every order of late, lost and repeated copies, of another Mac that starts it too, and of one
    /// more restart, over two clicks of the user.
    @Test func startAgainNeverTypesTwice() throws {
        let begin = State.start(projectID: Fixture.project, runBefore: "run1", Fixture.again)
        let totals = try explore(begin, lostWorld(.known), events: 3)
        #expect(totals.twice == 0 && totals.wrong == 0, "\(totals.twice) \(totals.firstWrong)")
        #expect(totals.repeats > 0 && totals.secondStarts > 0)
        #expect(Set(totals.outcomes.keys).isSuperset(of: ["unclear", "started and ended", "interrupted", "start over"]))
        // A server that doesn't know ids refuses the second copy, as long as it stored
        // the first one's run and isn't restarted once more.
        let older = try explore(begin, lostWorld(.unknown, hasFaults: false), events: 3)
        #expect(older.late == 0 && older.wrong == 0, "\(older.late) \(older.firstWrong)")
        #expect(older.repeats > 0)
    }

    /// The model sees both faults: a new id for a copy, and the new run told by its places.
    @Test func startAgainNeedsItsIDAndItsLabel() throws {
        for ids in [IDs.newForEachOpen, .newForEachStart] {
            #expect(try explore(State.start(projectID: Fixture.project, runBefore: "run1", Fixture.again), lostWorld(ids), events: 4, untilTwice: true).twice > 0)
        }
        let byPlaces = State.Start(label: "mine", slots: ["s1"])
        #expect(try explore(State.start(projectID: Fixture.project, runBefore: "run1", byPlaces), lostWorld(.known), events: 2).wrong > 0)
    }

    /// The model sees it when an id isn't used again.
    @Test func aNewIDForACopyTypesTwice() throws {
        for ids in [IDs.newForEachOpen, .newForEachStart] {
            let totals = try explore(State.start(projectID: Fixture.project, runBefore: nil, Fixture.start), world(ids), events: 3, untilTwice: true)
            #expect(totals.twice > 0)
        }
    }
}
