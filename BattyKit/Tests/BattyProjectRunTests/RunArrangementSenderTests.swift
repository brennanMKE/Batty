// RunArrangementSenderTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What is sent of the user's changes, against a server that keeps one arrangement as Belfry does.
@MainActor
struct RunArrangementSenderTests {
    private typealias Fixtures = RunningProjectFixtures

    private static let run = SessionRun(pin: "aa11", projectID: Fixtures.projectID, runID: "run")
    private static let key = ProjectRunKey(projectID: Fixtures.projectID, pin: "aa11")

    enum Fate {
        /// Written, and the answer is lost.
        case loseAnswer
        /// It never arrives, and the sender can't know.
        case drop
        case refuse(GatewayCallError)
    }

    @MainActor
    private final class Server {
        var id = "run"
        var state = RunState.running
        var slots: [String]
        var arrangement: String?
        var revision: UInt64 = 1
        private var lastWrite: String?
        var fates: [Fate] = []
        var isAway = false
        /// Runs before a write is looked at, with its number.
        var beforePut: ((Int) -> Void)?
        private(set) var kinds: [String] = []
        private(set) var puts: [RunArrangementPut] = []
        var rights = RunArrangementRights()

        init(_ root: RunArrangement.Node, slots: [String], titles: [String: String] = [:]) {
            self.slots = slots
            arrangement = RunArrangement(root: root, titles: titles, saved: [:]).encoded()
        }

        var now: RunArrangement? { arrangement.flatMap(RunArrangement.init(decoding:)) }

        func ask(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError> {
            kinds.append(call.kind)
            guard !isAway else { return .failure(RunCallProxy.lost) }
            switch call {
            case .run:
                var status = Fixtures.run(slots.map { Fixtures.running($0) }, state: state)
                (status.id, status.arrangement, status.arrangementRevision) = (id, arrangement, revision)
                return .success(.run(status))
            case .runPutArrangement(_, _, let put):
                puts.append(put)
                beforePut?(puts.count)
                switch fates.isEmpty ? nil : fates.removeFirst() {
                case nil: return write(put)
                case .loseAnswer:
                    _ = write(put)
                    return .failure(RunCallProxy.lost)
                case .drop: return .failure(RunCallProxy.lost)
                case .refuse(let error): return .failure(error)
                }
            default:
                Issue.record("the sender may not send \(call.kind)")
                return .failure(RunCallProxy.lost)
            }
        }

        /// `RunStore.putArrangement`.
        @discardableResult
        func write(_ put: RunArrangementPut) -> Result<GatewayReply, GatewayCallError> {
            if put.writeId != lastWrite {
                guard put.ifRevision == revision else { return .failure(refused(RunRefusal.Reason.arrangement)) }
                (arrangement, lastWrite) = (put.arrangement, put.writeId)
                revision += 1
            }
            return .success(.runArrangement(RunArrangementResult(run: id, arrangementRevision: revision)))
        }

        func refused(_ reason: String?, code: String = BelfryErrorCode.conflict) -> GatewayCallError {
            .runRefused(RunRefusal(error: "no", code: code, reason: reason))
        }

        /// Another Mac splits: a Pane with `slot` at the right.
        func addElsewhere(_ slot: String) {
            guard var theirs = now else { return }
            slots.append(slot)
            theirs.root = .joined(.horizontal, [theirs.root, Fixtures.terminals(slot)], sizes: nil)!
            write(RunArrangementPut(arrangement: theirs.encoded()!, ifRevision: revision, writeId: "other-\(revision)"))
        }

        private var count = 0

        func sender() -> RunArrangementSender {
            RunArrangementSender(ask: { await self.ask($0) }, rights: { _ in self.rights }, makeWriteID: {
                self.count += 1
                return "w\(self.count)"
            })
        }
    }

    /// A Session of this Mac. A Pane goes by its first slot when it is made.
    private struct Mac {
        private(set) var ids: [String: UUID] = [:]

        mutating func shows(_ panes: [[String]], _ direction: SplitDirection = .horizontal, sizes: [Double]? = nil, named titles: [String: String] = [:]) -> ShownArrangement {
            let leaves = panes.map { slots -> ShownArrangement.Tree in
                let id = ids[slots[0]] ?? UUID()
                ids[slots[0]] = id
                return .leaf(.init(id: id, content: .terminals(slots: slots)))
            }
            return ShownArrangement(root: .joined(.init(direction: direction, children: leaves, sizes: sizes)), titles: titles)
        }
    }

    private func panes(_ server: Server) -> [[String]] { server.now?.root.leaves.map(\.slots) ?? [] }

    private func add(_ from: ShownArrangement, _ to: ShownArrangement, _ sender: RunArrangementSender) async {
        sender.add(RunArrangementChange(from: from, to: to), for: Self.run)
        await awaitTaskBounded(sender.task(for: Self.run))
    }

    private func answered(_ sender: RunArrangementSender) async {
        sender.serverAnswered(pin: "aa11")
        await awaitTaskBounded(sender.task(for: Self.run))
    }

    // MARK: - One write

    @Test func aChangeIsReadThenWritten() async throws {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]], sizes: [0.7, 0.3], named: ["b": "Tests"]), sender)
        #expect(server.kinds == ["run", "runPutArrangement"])
        #expect(server.puts.first?.ifRevision == 1 && server.revision == 2)
        #expect(panes(server) == [["a"], ["b"]] && server.now?.titles == ["b": "Tests"])
        #expect(!sender.isBusy(Self.key))
    }

    @Test func aProjectWithoutAnArrangementGetsOne() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        (server.arrangement, server.revision) = (nil, 0)
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        #expect(panes(server).flatMap(\.self).contains("b") && server.now?.saved == [:] && server.revision == 1)
    }

    /// The terminals run on and keep their place.
    @Test func aClosedTabWritesNothing() async {
        let server = Server(Fixtures.split(.horizontal, [Fixtures.terminals("a", "x"), Fixtures.terminals("b")]), slots: ["a", "x", "b"]), sender = server.sender()
        var mac = Mac()
        let (all, some) = (mac.shows([["a", "x"], ["b"]]), mac.shows([["a"]]))
        await add(all, some, sender)
        #expect(server.puts.isEmpty && server.revision == 1 && !sender.isBusy(Self.key))
    }

    @Test func whatChangesMeanwhileGoesWithTheNextWrite() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c", "d"]), sender = server.sender()
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a", "b"]]), three = mac.shows([["a", "b", "c"]]), four = mac.shows([["a", "b", "c", "d"]])
        server.beforePut = { number in
            guard number == 1 else { return }
            sender.add(RunArrangementChange(from: two, to: three), for: Self.run)
            sender.add(RunArrangementChange(from: three, to: four), for: Self.run)
        }
        await add(one, two, sender)
        #expect(server.puts.count == 2 && panes(server) == [["a", "b", "c", "d"]] && !sender.isBusy(Self.key))
    }

    // MARK: - Two Macs

    @Test func aRefusedWriteIsRebasedNotRepeated() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.beforePut = { if $0 == 1 { server.addElsewhere("z") } }
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        #expect(server.kinds == ["run", "runPutArrangement", "run", "runPutArrangement"])
        #expect(server.puts.map(\.ifRevision) == [1, 2] && server.puts.map(\.writeId) == ["w1", "w2"])
        #expect(Set(panes(server)) == [["a"], ["b"], ["z"]])
    }

    @Test func itStopsAfterThreeConflicts() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.beforePut = { if $0 <= 3 { server.addElsewhere("z\($0)") } }
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        #expect(server.puts.count == 3 && !panes(server).contains(["b"]))
        #expect(sender.waiting(for: Self.run).count == 1)
        await answered(sender)
        #expect(server.puts.count == 4 && Set(panes(server)) == [["a"], ["b"], ["z1"], ["z2"], ["z3"]])
        #expect(sender.waiting(for: Self.run).isEmpty)
    }

    // MARK: - Without an answer

    /// Also when the user changed more meanwhile: that goes after it.
    @Test(arguments: [true, false]) func aLostAnswerRepeatsTheSameWrite(arrived: Bool) async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c"]), sender = server.sender()
        server.fates = [arrived ? .loseAnswer : .drop]
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]]), three = mac.shows([["a"], ["b"], ["c"]])
        await add(one, two, sender)
        #expect(server.puts.count == 1 && sender.waiting(for: Self.run).count == 1)
        // The next change is a reason to look again.
        await add(two, three, sender)
        #expect(server.puts.count == 3 && server.puts[1] == server.puts[0] && server.puts[2].writeId == "w2")
        #expect(server.revision == 3 && panes(server) == [["a"], ["b"], ["c"]] && !sender.isBusy(Self.key))
    }

    @Test func aLateCopyChangesNothing() async throws {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.fates = [.drop]
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        await answered(sender)
        let first = try #require(server.puts.first)
        #expect(server.puts.count == 2 && server.revision == 2)
        // The copy that was on its way arrives.
        _ = server.write(first)
        #expect(server.revision == 2)
        server.addElsewhere("z")
        let after = server.arrangement
        #expect(throws: GatewayCallError.self) { try server.write(first).get() }
        #expect(server.arrangement == after)
    }

    /// It arrived, and another Mac wrote after it.
    @Test func aRepeatThatIsRefusedDoublesNothing() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.fates = [.loseAnswer]
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        server.addElsewhere("z")
        let (after, revision) = (server.arrangement, server.revision)
        await answered(sender)
        #expect(server.arrangement == after && server.revision == revision && !sender.isBusy(Self.key))
    }

    @Test func changesWaitForTheServer() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c"]), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]]), three = mac.shows([["a"], ["b"], ["c"]])
        await add(one, two, sender)
        await add(two, three, sender)
        #expect(sender.waiting(for: Self.run) == [RunArrangementChange(from: one, to: three)] && server.puts.isEmpty)
        server.isAway = false
        sender.serverAnswered(pin: "another")
        #expect(sender.task(for: Self.run) == nil)
        await answered(sender)
        #expect(server.puts.count == 1 && panes(server) == [["a"], ["b"], ["c"]])
    }

    // MARK: - What is measured from what

    /// SplitTree gives the closed Pane's room to its neighbor. The divider that moves later is still the user's.
    @Test func aClosedPaneDoesNotHideTheNextSize() async throws {
        let server = Server(Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("b"), Fixtures.terminals("c")], [0.2, 0.4, 0.4]), slots: ["a", "b", "c"]), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        let all = mac.shows([["a"], ["b"], ["c"]], sizes: [0.2, 0.4, 0.4]), two = mac.shows([["b"], ["c"]], sizes: [0.6, 0.4]), moved = mac.shows([["b"], ["c"]], sizes: [0.25, 0.75])
        await add(all, two, sender)
        await add(two, moved, sender)
        server.isAway = false
        await answered(sender)
        guard case .split(let split)? = server.now?.root, let sizes = split.sizes else { throw CancellationError() }
        #expect(split.children.map(\.slots) == [["a"], ["b"], ["c"]])
        #expect(abs(sizes[1] / sizes[2] - 1 / 3) < 0.01, "\(sizes)")
    }

    // MARK: - Over a quit

    /// The steps stay steps, or the closed Pane would hide the size again.
    @Test func whatWaitedAtTheQuitIsSentAsItWas() async throws {
        let server = Server(Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("b"), Fixtures.terminals("c")], [0.2, 0.4, 0.4]), slots: ["a", "b", "c", "d"]), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        let all = mac.shows([["a"], ["b"], ["c"]], sizes: [0.2, 0.4, 0.4]), two = mac.shows([["b"], ["c"]], sizes: [0.6, 0.4])
        let moved = mac.shows([["b"], ["c"]], sizes: [0.25, 0.75], named: ["b": "Tests"]), more = mac.shows([["b"], ["c", "d"]], sizes: [0.25, 0.75], named: ["b": "Tests"])
        #expect(sender.keptText(for: Self.run) == nil)
        await add(all, two, sender)
        await add(two, moved, sender)
        let text = try #require(sender.keptText(for: Self.run))
        let changes = try #require(KeptArrangementChanges.read(text))
        #expect(changes == sender.waiting(for: Self.run) && changes.count == 2)

        let next = server.sender()
        next.restore(changes, for: Self.run)
        // Another Session of the same run kept the same.
        next.restore(changes, for: Self.run)
        #expect(next.task(for: Self.run) == nil && next.keptText(for: Self.run) == text, "nothing is asked before the server has answered")
        // The user goes on meanwhile. That comes after it.
        await add(moved, more, next)
        #expect(server.puts.isEmpty && next.waiting(for: Self.run).count == 2)
        server.isAway = false
        await answered(next)
        guard case .split(let split)? = server.now?.root, let sizes = split.sizes else { throw CancellationError() }
        #expect(server.puts.count == 1 && split.children.map(\.slots) == [["a"], ["b"], ["c", "d"]])
        #expect(abs(sizes[1] / sizes[2] - 1 / 3) < 0.01, "\(sizes)")
        #expect(next.keptText(for: Self.run) == nil && server.now?.titles == ["b": "Tests"])
    }

    /// The answer was lost with the quit. What another Mac did since stays.
    @Test func whatHadArrivedBeforeTheQuitChangesNothing() async throws {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.fates = [.loseAnswer]
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        let changes = try #require(sender.keptText(for: Self.run).flatMap(KeptArrangementChanges.read))
        server.addElsewhere("z")
        let after = server.arrangement
        let next = server.sender()
        next.restore(changes, for: Self.run)
        await answered(next)
        #expect(server.arrangement == after && server.puts.count == 1 && !next.isBusy(Self.key))
    }

    @Test func whatWaitedGoesOnlyToTheSameRun() async {
        var mac = Mac()
        let change = RunArrangementChange(from: mac.shows([["a"]]), to: mac.shows([["a"], ["b"]]))
        for (id, state) in [("new", RunState.running), ("run", .ended), ("run", .lost)] {
            let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
            (server.id, server.state) = (id, state)
            sender.restore([change], for: Self.run)
            await answered(sender)
            #expect(server.kinds == ["run"] && !sender.isBusy(Self.key) && sender.keptText(for: Self.run) == nil, "\(id) \(state)")
        }
        // Nor to a server that lets this Mac control nothing any more.
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.rights = RunArrangementRights(permissions: [.observeOthers])
        sender.restore([change], for: Self.run)
        await answered(sender)
        #expect(server.kinds.isEmpty && !sender.isBusy(Self.key))
    }

    /// Hours without the server: the file doesn't grow with each closed Pane.
    @Test func manyStepsAreJoined() async throws {
        let slots = (0..<50).map { "s\($0)" }
        let server = Server(Fixtures.terminals("a"), slots: ["a"] + slots), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        let one = mac.shows([["a"]])
        for slot in slots {
            let two = mac.shows([["a"], [slot]])
            await add(one, two, sender)
            await add(two, one, sender)
        }
        #expect(sender.waiting(for: Self.run).count == RunArrangementSender.mostSteps)
        await add(one, mac.shows([["a", "s0"]]), sender)
        server.isAway = false
        await answered(sender)
        #expect(server.puts.count == 1 && panes(server).contains(["a", "s0"]) && !sender.isBusy(Self.key))
    }

    @Test func whatIsTooLargeIsNotKept() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a"]), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        let title = String(repeating: "x", count: KeptArrangementChanges.maxBytes)
        await add(mac.shows([["a"]]), mac.shows([["a", "b"]], named: ["b": title]), sender)
        #expect(sender.waiting(for: Self.run).count == 1 && sender.keptText(for: Self.run) == nil)
    }

    @Test func damagedChangesAreNotRead() throws {
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]], sizes: [0.25, 0.75])
        let good = try #require(KeptArrangementChanges.text([RunArrangementChange(from: one, to: two)]))
        #expect(KeptArrangementChanges.read(good) == [RunArrangementChange(from: one, to: two)])
        #expect(KeptArrangementChanges.read("[]") == [])
        for text in ["", "7", "{}", "[7]", "[{}]", String(good.dropLast()), good + String(repeating: " ", count: KeptArrangementChanges.maxBytes)] {
            #expect(KeptArrangementChanges.read(text) == nil, "\(text.prefix(20))")
        }
        for (part, other) in [("0.25", "-0.25"), ("0.25", "0"), ("0.25", "1e300"), ("[0.25,0.75]", "[0.25]"), (#""b""#, #""a""#), (#""b""#, #""no id/""#)] {
            #expect(good.contains(part), "\(part)")
            #expect(KeptArrangementChanges.read(good.replacing(part, with: other)) == nil, "\(other)")
        }
        // Nested without end.
        let step = #"{"split":{"_0":{"children":["#, deep = String(repeating: step, count: 40_000)
        #expect(good.contains(#""split":{"_0":{"children":["#))
        #expect(KeptArrangementChanges.read(#"[{"from":{"titles":{}},"to":{"titles":{},"root":"# + deep) == nil)
        // More than any server takes.
        let many = mac.shows((0..<65).map { ["m\($0)"] })
        #expect(KeptArrangementChanges.read(try #require(KeptArrangementChanges.text([RunArrangementChange(from: one, to: many)]))) == nil)
        // Nothing of the Project was shown before.
        let none = RunArrangementChange(from: ShownArrangement(), to: one)
        #expect(KeptArrangementChanges.text([none]).flatMap(KeptArrangementChanges.read) == [none])
    }

    // MARK: - Names and places

    /// Nothing is written for a name alone, nor for a closed Tab. The name goes with the next change.
    @Test func aNewNameGoesWithTheNextWrite() async {
        let server = Server(Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("x")]), slots: ["a", "x", "b", "c"], titles: ["a": "Old"]), sender = server.sender()
        var mac = Mac()
        let before = mac.shows([["a"], ["x"]], named: ["a": "Old"]), closed = mac.shows([["a"]], named: ["a": "New"]), added = mac.shows([["a", "b"]], named: ["a": "New"])
        await add(before, closed, sender)
        #expect(server.puts.isEmpty)
        await add(closed, added, sender)
        #expect(server.puts.count == 1 && server.now?.titles == ["a": "New"])
        // It isn't said again over a name that another Mac gives.
        var theirs = server.now!
        theirs.titles["a"] = "Theirs"
        server.write(RunArrangementPut(arrangement: theirs.encoded()!, ifRevision: server.revision, writeId: "other"))
        await add(added, mac.shows([["a", "b", "c"]], named: ["a": "New"]), sender)
        #expect(server.now?.titles == ["a": "Theirs"] && panes(server) == [["a", "b", "c"], ["x"]])
    }

    @Test func aPlaceThatTheServerDidNotHaveYetGoesWithTheNextChange() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a"]), sender = server.sender()
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]]), three = mac.shows([["a"], ["b"], ["c"]])
        await add(one, two, sender)
        #expect(server.puts.isEmpty && !sender.isBusy(Self.key))
        server.slots = ["a", "b", "c"]
        await add(two, three, sender)
        #expect(panes(server) == [["a"], ["b"], ["c"]])
    }

    // MARK: - Nothing is written

    @Test func anotherRunGetsNothing() async {
        for (id, state) in [("new", RunState.running), ("run", .ended), ("run", .lost)] {
            let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
            (server.id, server.state) = (id, state)
            var mac = Mac()
            await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
            #expect(server.kinds == ["run"] && !sender.isBusy(Self.key), "\(id) \(state)")
        }
        // Started again while an answer was missing, at the same revision.
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.fates = [.drop]
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        (server.id, server.revision) = ("new", 1)
        await answered(sender)
        #expect(server.puts.count == 1 && panes(server) == [["a"]] && !sender.isBusy(Self.key))
    }

    @Test func aProjectThatIsGoneIsForgotten() async {
        for error in [Server(Fixtures.terminals("a"), slots: []).refused(nil, code: BelfryErrorCode.notFound), .runRefused(RunRefusal(error: "", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.notRunning)),
                      .belfry(.http(status: 404, message: ""))] {
            let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
            server.fates = [.refuse(error)]
            var mac = Mac()
            await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
            await answered(sender)
            #expect(server.puts.count == 1 && !sender.isBusy(Self.key), "\(error)")
        }
    }

    @Test func aWatchingMacWritesNothing() async {
        for rights in [RunArrangementRights(permissions: [.observeOthers]), RunArrangementRights(permissions: [.controlOwn], controllable: [])] {
            let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c"]), sender = server.sender()
            server.rights = rights
            var mac = Mac()
            let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]]), three = mac.shows([["a"], ["b"], ["c"]])
            await add(one, two, sender)
            #expect(server.kinds.isEmpty && !sender.isBusy(Self.key))
            // What it arranged for itself stays its own.
            server.rights = RunArrangementRights(permissions: [.controlOwn], controllable: ["t"])
            await answered(sender)
            #expect(server.kinds.isEmpty)
            await add(two, three, sender)
            // A Tab that has no place there gets one with the next write.
            #expect(server.puts.count == 1 && panes(server) == [["a"], ["b"], ["c"]])
        }
    }

    /// ⌘T in another Mac's Project, then Detach: the list doesn't have the new Tab yet, and no
    /// Session says so any more.
    @Test func whatWasAllowedIsSentAlsoWhenTheListSaysNoneLater() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c"]), sender = server.sender()
        server.rights = RunArrangementRights(permissions: [.controlOwn])
        server.isAway = true
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a"], ["b"]]), three = mac.shows([["a"], ["b"], ["c"]])
        await add(one, two, sender)
        server.rights.controllable = []
        server.isAway = false
        await answered(sender)
        #expect(server.puts.count == 1 && panes(server) == [["a"], ["b"]] && !sender.isBusy(Self.key))
        // But not once this Mac may control nothing on that server.
        server.rights.controllable = nil
        server.isAway = true
        await add(two, three, sender)
        let asked = server.kinds.count
        server.rights.permissions = [.observeOthers]
        server.isAway = false
        await answered(sender)
        #expect(server.kinds.count == asked && !sender.isBusy(Self.key))
    }

    @Test func aRefusalSendsNothingMoreUntilTheRightsChange() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b", "c", "d"]), sender = server.sender()
        server.rights = RunArrangementRights(permissions: [.controlOwn])
        server.fates = [.refuse(server.refused(nil, code: BelfryErrorCode.notPermitted))]
        var mac = Mac()
        let one = mac.shows([["a"]]), two = mac.shows([["a", "b"]]), three = mac.shows([["a", "b", "c"]]), four = mac.shows([["a", "b", "c", "d"]])
        await add(one, two, sender)
        await answered(sender)
        await add(two, three, sender)
        #expect(server.kinds == ["run", "runPutArrangement"] && !sender.isBusy(Self.key))
        server.rights.controllable = ["t"]
        await add(three, four, sender)
        #expect(server.puts.count == 2 && panes(server) == [["a", "b", "c", "d"]])
    }

    @Test(arguments: [#"{"v":2,"root":{"pane":["a"]}}"#, #"{"v":1,"root":{"pane":["a","a"]}}"#, "[1]"])
    func aNewerVersionIsNeverOverwritten(text: String) async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.arrangement = text
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        #expect(server.kinds == ["run"] && server.arrangement == text && !sender.isBusy(Self.key))
    }

    /// The last one that fitted stays, and later changes are written.
    @Test func whatCannotBeWrittenIsDropped() async {
        let many = (0..<70).map { ["m\($0)"] }
        let server = Server(Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("b")]), slots: ["a", "b", "c"] + many.flatMap(\.self)), sender = server.sender()
        var mac = Mac()
        let two = mac.shows([["a"], ["b"]]), all = mac.shows([["a"], ["b"]] + many), again = mac.shows([["a", "c"], ["b"]])
        await add(two, all, sender)
        #expect(server.kinds == ["run"] && !sender.isBusy(Self.key))
        await add(all, again, sender)
        #expect(server.puts.count == 1 && panes(server) == [["a", "c"], ["b"]])
        // Nor does one wait that the server calls invalid.
        server.fates = [.refuse(server.refused(nil, code: BelfryErrorCode.invalidRequest))]
        await add(two, mac.shows([["a"], ["b"], ["m1"]]), sender)
        #expect(server.puts.count == 2 && !sender.isBusy(Self.key))
    }

    @Test func whatIsDroppedIsNotSentLater() async {
        let server = Server(Fixtures.terminals("a"), slots: ["a", "b"]), sender = server.sender()
        server.isAway = true
        var mac = Mac()
        await add(mac.shows([["a"]]), mac.shows([["a"], ["b"]]), sender)
        sender.drop(Self.key)
        server.isAway = false
        await answered(sender)
        await sender.settled(Self.key)
        #expect(server.kinds == ["run"] && !sender.isBusy(Self.key))
    }
}
