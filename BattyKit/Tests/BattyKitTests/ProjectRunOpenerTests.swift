// ProjectRunOpenerTests.swift

@testable import BattyKit
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// Passes calls on to a Mac's gateway, and loses or delays the starts a test names.
nonisolated final class RunCallProxy: GatewayCalling, @unchecked Sendable {
    enum Fate: Sendable {
        case pass
        /// The server does it. Its answer is lost, once `then` is done.
        case loseAnswer(then: @Sendable () async -> Void)
        /// The answer is lost before the server has one; that comes in `lateAnswers`.
        case loseBeforeAnswer(when: @Sendable () async -> Void)
        /// It never reaches the server, and the sender can't know. `then` runs before the sender hears.
        case drop(then: @Sendable () async -> Void)
        static let drop = Fate.drop {}
    }

    static let lost = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, message: "")

    let lateAnswers = AsyncMailbox<Result<GatewayReply, GatewayCallError>>()
    private let forward: @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>
    private let lock = NSLock()
    private var fates: [Fate]
    private var recorded: [GatewayCall] = []

    init(starts fates: [Fate] = [], _ forward: @escaping @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>) {
        self.fates = fates
        self.forward = forward
    }

    var calls: [GatewayCall] { lock.withLock { recorded } }
    var kinds: [String] { calls.map(\.kind) }
    /// Every start sent, adoptions left out.
    var starts: [RunStartRequest] {
        calls.compactMap { if case .runStart(_, _, let request) = $0, request.adopt != true { request } else { nil } }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let fate = lock.withLock { () -> Fate in
            recorded.append(call)
            guard case .runStart = call, !fates.isEmpty else { return .pass }
            return fates.removeFirst()
        }
        switch fate {
        case .pass:
            return try await forward(call).get()
        case .loseAnswer(let then):
            _ = await forward(call)
            await then()
        case .loseBeforeAnswer(let when):
            let (forward, lateAnswers) = (forward, lateAnswers)
            Task { lateAnswers.put(await forward(call)) }
            await when()
        case .drop(let then):
            await then()
        }
        throw Self.lost
    }
}

/// `TestClock`, except that the opener's pause between two questions runs `onPoll` instead.
nonisolated final class PollClock: SchedulingClock, @unchecked Sendable {
    let base = TestClock()
    private let onPoll: @Sendable (Int) async -> Void
    private let lock = NSLock()
    private var count = 0

    init(onPoll: @escaping @Sendable (Int) async -> Void = { _ in }) { self.onPoll = onPoll }

    var polls: Int { lock.withLock { count } }
    var now: Date { base.now }
    var uptime: Duration { base.uptime }
    func sleepStrictly(for duration: Duration) async { await base.sleepStrictly(for: duration) }
    func sleep(for duration: Duration) async {
        guard duration == .seconds(1) else { return await base.sleep(for: duration) }
        await onPoll(lock.withLock {
            count += 1
            return count
        })
    }
}

/// `ProjectRunOpener` on the real gateway against a real `BelfryServer` on 127.0.0.1, which counts what it types.
struct ProjectRunOpenerTests {
    private static let typed = ["make serve\n", "swift test\n"]
    private static let labels = ["batty.project": RunningProjectFixtures.projectID.uuidString.lowercased()]

    private static func project(runs: Bool = true, serve: String = "make serve") -> Project {
        RunningProjectFixtures.project(tabs: [
            ProjectTab(title: "Server", startupCommand: serve), ProjectTab(title: "Tests", startupCommand: "swift test"), ProjectTab(title: "Shell"),
        ], folder: "/", runs: runs)
    }

    private func withServer(permissions: DevicePermissions = .standard, limits: TerminalLimits = .init(), runs: Bool = true, runsFile: URL? = nil,
                            _ body: (EndToEndHarness) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, limits: limits, runs: runs, runsFile: runsFile)
        do {
            try await body(harness)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func opener(_ calls: any GatewayCalling, clock: any SchedulingClock = PollClock(), unclear: AsyncMailbox<String> = AsyncMailbox()) -> ProjectRunOpener {
        ProjectRunOpener(projectID: RunningProjectFixtures.projectID, server: RemoteServerRef(pin: "", name: "loopback"), calls: calls, clientName: "batty",
                         clock: clock) { unclear.put($0) }
    }

    /// The harness's own Mac.
    private func here(_ harness: EndToEndHarness, _ starts: RunCallProxy.Fate...) -> RunCallProxy {
        RunCallProxy(starts: starts) { await harness.call(Self.aimed($0, at: harness.target)) }
    }

    private func there(_ mac: EndToEndHarness.OtherMac) -> RunCallProxy {
        RunCallProxy { await mac.call(Self.aimed($0, at: mac.target)) }
    }

    private nonisolated static func aimed(_ call: GatewayCall, at target: GatewayServerTarget) -> GatewayCall {
        switch call {
        case .run(_, let id): .run(target, projectID: id)
        case .terminals(_, let labels): .terminals(target, labels: labels)
        case .runStart(_, let id, let request): .runStart(target, projectID: id, request)
        case .runAddMembers(_, let id, let terminals): .runAddMembers(target, projectID: id, terminals: terminals)
        default: call
        }
    }

    /// Looks, expects that nothing runs, and starts.
    private func lookAndStart(_ opener: ProjectRunOpener, _ project: Project? = nil) async throws -> ProjectRunOutcome {
        let project = project ?? Self.project()
        #expect(await opener.look() == .notRunning(isLost: false))
        return await opener.start(try ProjectRunDefinition.make(project), of: project)
    }

    private func running(_ outcome: ProjectRunOutcome, _ location: SourceLocation = #_sourceLocation) throws -> ProjectRunning {
        guard case .running(let running) = outcome else {
            Issue.record("expected it to run, got \(outcome)", sourceLocation: location)
            throw CancellationError()
        }
        return running
    }

    private static func endAll(_ harness: EndToEndHarness) async {
        for terminal in await harness.provider.terminals() where terminal.state == .running {
            try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: harness.gateway.pin.hex))
        }
    }

    // MARK: - A start

    @Test func eachCommandRunsOnce() async throws {
        try await withServer { harness in
            let calls = here(harness)
            let first = try running(await lookAndStart(opener(calls)))
            #expect(first.startedHere && first.results.map(\.status) == [201, 201, 201])
            #expect(first.terminals.map(\.description) == ["Server", "Tests", "Shell"])
            #expect(first.run.arrangement.flatMap(RunArrangement.init(decoding:))?.root.slots == first.run.slots.map(\.slot))
            #expect(first.terminals.map { $0.labels["batty.slot"] } == ["0.0", "0.1", "0.2"])
            #expect(first.terminals.allSatisfy { $0.client == "batty" && $0.tags == ["project.site"] })
            #expect(harness.provider.typed == Self.typed)
            // Open again.
            let second = try running(await opener(calls).look())
            #expect(second.run.id == first.run.id && !second.startedHere)
            #expect(Set(second.terminals.map(\.id)) == Set(first.terminals.map(\.id)))
            #expect(harness.provider.typed == Self.typed && calls.starts.count == 1)
        }
    }

    @Test func aProjectThatRunsNoCommandsSendsNone() async throws {
        try await withServer { harness in
            let calls = here(harness)
            let started = try running(await lookAndStart(opener(calls), Self.project(runs: false)))
            #expect(started.startedHere)
            #expect(harness.provider.typed.isEmpty)
            #expect(calls.starts.first?.definition?.inline?.contains("make serve") == false)
        }
    }

    @Test func aLiveRunIsNeverStarted() async throws {
        try await withServer { harness in
            let calls = here(harness), other = there(try harness.otherMac())
            let (one, two) = (opener(calls), opener(other))
            let project = Self.project()
            // Both saw that nothing runs; the second one's sheet waited.
            #expect(await two.look() == .notRunning(isLost: false))
            let first = try running(await lookAndStart(one))
            let second = try running(await two.start(try ProjectRunDefinition.make(project), of: project))
            #expect(second.run.id == first.run.id && !second.startedHere && second.results.isEmpty)
            #expect(second.terminals.count == 3)
            // One look allows one start, and none allows none.
            let definition = try ProjectRunDefinition.make(project)
            #expect(await one.start(definition, of: project) == .startOver)
            #expect(await opener(calls).start(definition, of: project) == .startOver)
            #expect(await one.adopt(project) == .startOver)
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    @Test func twoMacsAtOnceMakeOneRun() async throws {
        try await withServer { harness in
            let (one, two) = (opener(here(harness)), opener(there(try harness.otherMac())))
            let project = Self.project()
            let (a, b) = (try ProjectRunDefinition.make(project), try ProjectRunDefinition.make(project))
            #expect(await one.look() == .notRunning(isLost: false))
            #expect(await two.look() == .notRunning(isLost: false))
            async let first = one.start(a, of: project)
            async let second = two.start(b, of: project)
            let both = [try running(await first), try running(await second)]
            #expect(both.filter(\.startedHere).count == 1 && Set(both.map(\.run.id)).count == 1)
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func aRefusedStartSaysWhy() async throws {
        try await withServer(permissions: []) { harness in
            let outcome = try await lookAndStart(opener(here(harness)))
            #expect(outcome == .mayNotStart)
        }
        try await withServer { harness in
            harness.provider.refuseCreatesAtCapacity()
            guard case .limit = try await lookAndStart(opener(here(harness))) else {
                Issue.record("expected the limit")
                return
            }
            #expect(harness.provider.typed.isEmpty)
        }
    }

    // MARK: - Terminals without a run

    @Test func olderTerminalsAreAdoptedAndNothingIsTyped() async throws {
        // A command that a start refuses doesn't matter here.
        for serve in ["make serve", "make\tserve"] {
            try await withServer { harness in
                for id in ["old1", "old2"] { harness.provider.add(id, creator: harness.creator, replay: Data(), outputOffset: 0, labels: Self.labels) }
                let calls = here(harness)
                let open = opener(calls)
                guard case .older(let older) = await open.look() else {
                    Issue.record("expected the older terminals")
                    return
                }
                #expect(older.map(\.id) == ["old1", "old2"])
                let adopted = try running(await open.adopt(Self.project(serve: serve)))
                #expect(adopted.run.slots.compactMap(\.terminal) == ["old1", "old2"])
                #expect(!adopted.startedHere && adopted.terminals.map(\.id) == ["old1", "old2"])
                #expect(harness.provider.typed.isEmpty && calls.starts.isEmpty)
                #expect(await harness.provider.terminals().count == 2)
                #expect(try running(await opener(calls).look()).run.id == adopted.run.id)
            }
        }
    }

    @Test func anAdoptionSaysThatItOnlyAdopts() async throws {
        try await withServer { harness in
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: Self.labels)
            let calls = here(harness)
            let open = opener(calls)
            _ = await open.look()
            _ = try running(await open.adopt(Self.project()))
            let request = try #require(calls.calls.compactMap { if case .runStart(_, _, let request) = $0 { request } else { nil } }.first)
            // An older server, and an older helper, know only the first two.
            #expect(request.adopt == true && request.commandsHash == ProjectRunOpener.refusedHash && request.adoptOnly == true)
        }
    }

    /// Also for a Project without commands, for which Belfry asks for no hash, and on a server
    /// that doesn't know `adoptOnly`.
    @Test(arguments: [true, false])
    func olderTerminalsThatEndBeforeTheAdoptionStartNothing(knowsAdoptOnly: Bool) async throws {
        for runs in [true, false] {
            try await withServer { harness in
                harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: Self.labels)
                let refusals = AsyncMailbox<String?>()
                let calls = RunCallProxy { call in
                    var call = Self.aimed(call, at: harness.target)
                    if !knowsAdoptOnly, case .runStart(let target, let id, var request) = call {
                        request.adoptOnly = nil
                        call = .runStart(target, projectID: id, request)
                    }
                    let answer = await harness.call(call)
                    if case .failure(.runRefused(let refusal)) = answer, refusal.code == BelfryErrorCode.conflict { refusals.put(refusal.reason) }
                    return answer
                }
                let open = opener(calls)
                guard case .older = await open.look() else {
                    Issue.record("expected the older terminal")
                    return
                }
                await Self.endAll(harness)
                #expect(await open.adopt(Self.project(runs: runs)) == .startOver)
                #expect(refusals.buffered == [knowsAdoptOnly ? RunRefusal.Reason.nothingToAdopt : RunRefusal.Reason.commands])
                #expect(calls.kinds.last == "runStart")
                #expect(await harness.provider.terminals().map(\.id) == ["old"])
                #expect(harness.provider.typed.isEmpty)
            }
        }
    }

    @Test func aTerminalThisMacMayNotSeeStopsTheStart() async throws {
        try await withServer { harness in
            harness.provider.add("hidden", creator: .local(client: "x"), replay: Data(), outputOffset: 0, labels: Self.labels)
            let outcome = try await lookAndStart(opener(here(harness)))
            #expect(outcome == .watchOnly([], .notPermitted))
            #expect(await harness.provider.terminals().map(\.id) == ["hidden"])
        }
    }

    @Test func anotherMacsOlderTerminalsAreOnlyWatched() async throws {
        try await withServer { harness in
            let open = opener(there(try harness.otherMac()))
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: Self.labels)
            guard case .older = await open.look(), case .watchOnly(let seen, .notPermitted) = await open.adopt(Self.project()) else {
                Issue.record("expected to watch")
                return
            }
            #expect(seen.map(\.id) == ["old"])
        }
    }

    @Test func aStrayJoinsTheRun() async throws {
        try await withServer { harness in
            let calls = here(harness)
            let run = try running(await lookAndStart(opener(calls))).run
            // Not this Mac's to control, and older, so it is asked for first.
            harness.provider.add("theirs", creator: .device(name: "Other", keyHash: "bb"), replay: Data(), outputOffset: 0,
                                 createdAt: Date(timeIntervalSince1970: 1), labels: Self.labels)
            harness.provider.add("late", creator: harness.creator, replay: Data(), outputOffset: 0, labels: Self.labels)
            let again = try running(await opener(calls).look())
            #expect(again.run.id == run.id && again.notJoined == ["theirs"])
            #expect(again.run.slots.compactMap(\.terminal).last == "late" && again.run.slots.count == 4)
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func aCopiedLabelJoinsNothing() async throws {
        try await withServer(permissions: [.controlOwn, .controlOthers, .observeLocal]) { harness in
            harness.provider.add("copy", creator: .local(client: "claude"), replay: Data(), outputOffset: 0, labels: Self.labels)
            let calls = here(harness)
            #expect(await opener(calls).look() == .watchOnly([], .unprovenTerminals))
            await Self.endAll(harness)
            _ = try running(await lookAndStart(opener(calls)))
            harness.provider.add("copy2", creator: .local(client: "claude"), replay: Data(), outputOffset: 0, labels: Self.labels)
            let again = try running(await opener(calls).look())
            #expect(again.run.slots.count == 3 && again.notJoined.isEmpty)
            #expect(!calls.kinds.contains("runAddMembers"))
        }
    }

    // MARK: - A lost answer

    @Test func aLostAnswerAttachesToOurRun() async throws {
        try await withServer { harness in
            let calls = here(harness, .loseAnswer {})
            let found = try running(await lookAndStart(opener(calls)))
            #expect(found.startedHere && found.terminals.count == 3)
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    /// The run and the list come from two questions.
    @Test func aRunThatEndsWhileItIsLookedAtCanBeStarted() async throws {
        try await withServer { harness in
            _ = try running(await lookAndStart(opener(here(harness))))
            let mac = RunCallProxy { call in
                if case .terminals = call { await Self.endAll(harness) }
                return await harness.call(Self.aimed(call, at: harness.target))
            }
            let open = opener(mac)
            #expect(await open.look() == .notRunning(isLost: false))
            #expect(mac.kinds == ["run", "terminals", "run", "terminals"])
            let project = Self.project()
            let again = try running(await open.start(try ProjectRunDefinition.make(project), of: project))
            #expect(again.startedHere && harness.provider.typed == Self.typed + Self.typed)
        }
    }

    @Test func aLostStartThatEndedIsNotRepeated() async throws {
        try await withServer { harness in
            let calls = here(harness, .loseAnswer { await Self.endAll(harness) })
            guard case .startedAndEnded(let run?) = try await lookAndStart(opener(calls)) else {
                Issue.record("expected that it ended")
                return
            }
            #expect(run.state == .ended)
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    @Test func anotherMacsRunThatEndedIsUnclear() async throws {
        try await withServer { harness in
            let other = opener(there(try harness.otherMac()))
            let project = Self.project()
            let definition = try ProjectRunDefinition.make(project)
            #expect(await other.look() == .notRunning(isLost: false))
            let calls = here(harness, .drop {
                _ = await other.start(definition, of: project)
                await Self.endAll(harness)
            })
            let unclear = AsyncMailbox<String>()
            let outcome = try await lookAndStart(opener(calls, unclear: unclear))
            #expect(outcome == .unclear(RunCallProxy.lost))
            #expect(unclear.buffered.count == 1)
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    @Test func aStartStillGoingOnIsNotRepeated() async throws {
        try await withServer { harness in
            let gate = TestTeardownReapGate()
            let provider = harness.provider
            provider.holdNextAnswer(at: gate)
            // Its first terminal is there, and the server hasn't stored the run.
            let calls = here(harness, .loseBeforeAnswer { _ = await provider.created.next() })
            let clock = PollClock { poll in
                guard poll == 2 else { return }
                gate.open()
                _ = await calls.lateAnswers.next()
            }
            let found = try running(await lookAndStart(opener(calls, clock: clock)))
            gate.open()
            #expect(found.startedHere && clock.polls == 2)
            #expect(found.run.slots.map(\.state) == [.running, .running, .running])
            #expect(calls.starts.count == 1 && provider.typed == Self.typed)
        }
    }

    @Test func aStartThatNeverArrivedIsSentOnceMore() async throws {
        try await withServer { harness in
            let calls = here(harness, .drop)
            let started = try running(await lookAndStart(opener(calls)))
            #expect(started.startedHere && calls.starts.count == 2)
            #expect(calls.starts.first == calls.starts.last)
            #expect(harness.provider.typed == Self.typed)
            // The first one arrives after all.
            let first = try #require(calls.starts.first)
            let late = await harness.call(.runStart(harness.target, projectID: started.run.projectId, first))
            guard case .success(.runStarted(let answer)) = late else {
                Issue.record("expected the live run")
                return
            }
            #expect(!answer.started && answer.run.id == started.run.id)
            #expect(harness.provider.typed == Self.typed)
        }
    }

    /// Belfry answers 500 when it can't store the run, and its terminals go on.
    @Test func aStartWhoseRunWasNotStoredIsAdopted() async throws {
        let folder = TestTemporaryDirectory.directory("runs")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "project-runs.json")
        try await withServer(runsFile: file) { harness in
            // A folder in the file's place.
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            let calls = here(harness)
            let clock = PollClock { poll in if poll == 5 { try? FileManager.default.removeItem(at: file) } }
            let adopted = try running(await lookAndStart(opener(calls, clock: clock)))
            #expect(clock.polls == 5 && calls.starts.count == 1)
            #expect(adopted.startedHere && adopted.run.slots.map(\.state) == [.running, .running, .running])
            #expect(adopted.run.arrangement == calls.starts.first?.arrangement)
            #expect(harness.provider.typed == Self.typed)
            #expect(await harness.provider.terminals().count == 3)
        }
    }

    @Test func aSecondLostAnswerStops() async throws {
        try await withServer { harness in
            let calls = here(harness, .drop, .drop)
            let unclear = AsyncMailbox<String>()
            let outcome = try await lookAndStart(opener(calls, unclear: unclear))
            #expect(outcome == .unclear(RunCallProxy.lost))
            #expect(calls.starts.count == 2 && calls.kinds.last == "runStart")
            #expect(unclear.buffered.count == 1)
            #expect(harness.provider.typed.isEmpty)
        }
    }

    @Test func aCancelledOpenStartsNothingMore() async throws {
        try await withServer { harness in
            let project = Self.project(), definition = try ProjectRunDefinition.make(project)
            let calls = here(harness, .drop)
            let early = opener(calls)
            #expect(await early.look() == .notRunning(isLost: false))
            let notSent = Task { await early.start(definition, of: project) }
            notSent.cancel()
            #expect(await notSent.value == .cancelled)
            #expect(calls.starts.isEmpty)

            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            let held = here(harness, .loseBeforeAnswer {
                reached.put(())
                _ = await go.next()
            })
            let open = opener(held)
            #expect(await open.look() == .notRunning(isLost: false))
            let sent = Task { await open.start(definition, of: project) }
            _ = await reached.next()
            sent.cancel()
            go.put(())
            #expect(await sent.value == .unclear(nil))
            // It goes on at the server, once.
            guard case .success(.runStarted(let started))? = await held.lateAnswers.next() else {
                Issue.record("expected the start")
                return
            }
            #expect(started.started && held.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    // MARK: - Servers and helpers that can't

    @Test func anOlderHelperGetsNothing() async throws {
        let calls = RunCallProxy { _ in .failure(.helperTooOld) }
        #expect(await opener(calls).look() == .helperTooOld)
        #expect(calls.kinds == ["run"])
    }

    @Test func aServerWithoutRunsIsLeftAlone() async throws {
        try await withServer(runs: false) { harness in
            let calls = here(harness)
            #expect(await opener(calls).look() == .noRuns)
            #expect(calls.kinds == ["run"])
        }
    }

    @Test func aServerThatDoesNotAnswerInTimeOpensNothing() async throws {
        let calls = RunCallProxy { _ in
            await Self.never()
            return .failure(.gatewayUnavailable(reason: "cancelled"))
        }
        let clock = TestClock()
        let open = opener(calls, clock: clock)
        let look = Task { await open.look() }
        guard await clock.waitForSleepers(1) else {
            Issue.record("no time limit")
            look.cancel()
            return
        }
        #expect(await clock.advance(by: .seconds(9)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        #expect(await look.value == .failed(ProjectRunOpenState.noAnswer))
        #expect(calls.kinds == ["run"])
    }

    /// A helper that hangs with its connection open.
    @Test func aStartWithoutAnyAnswerEndsUnclearAndIsNotRepeated() async throws {
        let calls = RunCallProxy { call in
            guard case .runStart = call else {
                return if case .run = call { .failure(.runRefused(RunRefusal(error: "no", code: BelfryErrorCode.notFound))) } else { .success(.terminals([])) }
            }
            await Self.never()
            return .failure(.gatewayUnavailable(reason: "cancelled"))
        }
        let clock = TestClock(), unclear = AsyncMailbox<String>()
        let open = opener(calls, clock: clock, unclear: unclear)
        #expect(await open.look() == .notRunning(isLost: false))
        let project = Self.project(), definition = try ProjectRunDefinition.make(project)
        let start = Task { await open.start(definition, of: project) }
        guard await clock.waitForSleepers(1) else {
            Issue.record("no time limit")
            start.cancel()
            return
        }
        #expect(await clock.advance(by: ProjectRunOpener.startLimit - .seconds(1)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        #expect(await start.value == .unclear(ProjectRunOpenState.noAnswer))
        #expect(calls.starts.count == 1 && calls.kinds.suffix(2) == ["run", "terminals"] && unclear.buffered.count == 1)
    }

    @Test func aCancelledLookIsNotAFailure() async throws {
        let asked = AsyncMailbox<Void>()
        let calls = RunCallProxy { _ in
            asked.put(())
            await Self.never()
            return .failure(.gatewayUnavailable(reason: "cancelled"))
        }
        let open = opener(calls)
        let look = Task { await open.look() }
        _ = await asked.next()
        look.cancel()
        #expect(await look.value == .cancelled)
        #expect(calls.kinds == ["run"])
    }

    /// Until the task is cancelled.
    private nonisolated static func never() async {
        let (never, continuation) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        continuation.finish()
    }

    /// What a released Batty does with the terminals of a start: each place finds its own.
    @Test func theOldWayFindsTheTerminalsOfAStart() async throws {
        try await withServer { harness in
            let started = try running(await lookAndStart(opener(here(harness))))
            for (index, terminal) in started.terminals.enumerated() {
                let request = ProjectSlotRequest(projectID: RunningProjectFixtures.projectID, paneIndex: 0, tabIndex: index, workingDirectory: "/")
                let states = AsyncMailbox<RemoteTerminalSnapshot>()
                let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: harness.target.pin, name: "loopback"), request: .projectSlot(request),
                                                  channel: harness.client, clock: TestClock(), clientName: "batty") { states.put($0) }
                bridge.setSink(RecordingRemoteSink())
                bridge.start()
                bridge.handleResize(RemoteTerminalBridgeTests.grid)
                let found = await states.next { $0.slotResolution != nil }
                #expect(found?.terminalID == terminal.id && found?.slotResolution == .reconnected)
                bridge.close()
            }
            #expect(await harness.provider.terminals().count == 3)
            #expect(harness.provider.typed == Self.typed)
        }
    }
}
