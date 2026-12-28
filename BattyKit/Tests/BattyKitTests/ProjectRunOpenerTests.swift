// ProjectRunOpenerTests.swift

@testable import BattyKit
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// The fakes say what an older helper says, unless they say something else.
extension GatewayCalling {
    nonisolated func passesStartIDs() async -> Bool? { false }
    nonisolated func passesInputNotTyped() async -> Bool { false }
    nonisolated func passesRestartGuards() async -> Bool? { false }
}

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
    /// Nil while no helper is connected.
    private var passesIDs: Bool?
    private var passesNotTyped: Bool
    private var passesGuards: Bool? = false
    private let lock = NSLock()
    private var fates: [Fate]
    private var recorded: [GatewayCall] = []
    private var steps = 0

    init(starts fates: [Fate] = [], passesStartIDs: Bool? = false, passesInputNotTyped: Bool = false, _ forward: @escaping @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>) {
        self.fates = fates
        passesIDs = passesStartIDs
        passesNotTyped = passesInputNotTyped
        self.forward = forward
    }

    var calls: [GatewayCall] { lock.withLock { recorded } }
    var kinds: [String] { calls.map(\.kind) }
    /// Counts each call when it is sent and again when it returns.
    var progress: Int { lock.withLock { steps } }

    /// `progress` for one wait. After `limit` more calls it stands still, so the hang guard still ends
    /// the wait for a task that asks without end.
    func progressOfOneWait(limit: Int = 500) -> @Sendable () -> Int {
        let last = progress + 2 * limit
        return { min(self.progress, last) }
    }

    /// Every start sent, adoptions left out.
    var starts: [RunStartRequest] {
        calls.compactMap { if case .runStart(_, _, let request) = $0, request.adopt != true { request } else { nil } }
    }

    func passesStartIDs() async -> Bool? { lock.withLock { passesIDs } }

    func passesInputNotTyped() async -> Bool { lock.withLock { passesNotTyped } }

    func passesRestartGuards() async -> Bool? { lock.withLock { passesGuards } }

    /// Whether the helper passes a Restart's guards on, from now on.
    func passRestartGuards(_ passes: Bool?) { lock.withLock { passesGuards = passes } }

    /// Another helper answers from now on.
    func replaceHelper(passesStartIDs: Bool?, passesInputNotTyped: Bool = false) {
        lock.withLock { (passesIDs, passesNotTyped) = (passesStartIDs, passesInputNotTyped) }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let fate = lock.withLock { () -> Fate in
            recorded.append(call)
            steps += 1
            guard case .runStart = call, !fates.isEmpty else { return .pass }
            return fates.removeFirst()
        }
        defer { lock.withLock { steps += 1 } }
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
        case .info: .info(target)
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

    // MARK: - Commands that only a paste carries

    private static let tabbed = "for i in 1 2; do\n\techo $i\ndone"

    /// A Mac whose helper is `isNew`, and a server that lists `terminals.input.paste` while `pastes` says so.
    private func pasting(_ harness: EndToEndHarness, isNew: Bool = true, starts: [RunCallProxy.Fate] = [], pastes: @escaping @Sendable () -> Bool = { true }) -> RunCallProxy {
        RunCallProxy(starts: starts, passesStartIDs: isNew, passesInputNotTyped: isNew) { call in
            let result = await harness.call(Self.aimed(call, at: harness.target))
            guard case .success(.info(var info)) = result, !pastes() else { return result }
            info.capabilities?.removeAll { [ServerCapability.terminalsInputPaste, ServerCapability.projectsRunsStartOnce].contains($0) }
            return .success(.info(info))
        }
    }

    @Test func aServerThatPastesGetsTheCommandAsItIs() async throws {
        let long = String(repeating: "x", count: 3_000)
        for command in [Self.tabbed, long] {
            try await withServer { harness in
                let project = Self.project(serve: command), opener = opener(pasting(harness))
                #expect(await opener.look() == .notRunning(isLost: false))
                #expect(opener.pastesCommands)
                let definition = try ProjectRunDefinition.make(project, pastesCommands: opener.pastesCommands)
                #expect(try running(await opener.start(definition, of: project)).startedHere)
                #expect(harness.provider.typed == [command + "\n", "swift test\n"])
            }
        }
    }

    /// Also when the server doesn't answer, and while something runs.
    @Test func anOlderServerOrHelperKeepsTheLimits() async throws {
        try await withServer { harness in
            let older = opener(pasting(harness) { false })
            #expect(await older.look() == .notRunning(isLost: false))
            #expect(!older.pastesCommands)
            let calls = pasting(harness, isNew: false), olderHelper = opener(calls)
            #expect(await olderHelper.look() == .notRunning(isLost: false))
            #expect(!olderHelper.pastesCommands && !calls.kinds.contains("info"))
            let silent = opener(RunCallProxy(passesInputNotTyped: true) { call in
                if case .info = call { return .failure(RunCallProxy.lost) }
                return await harness.call(Self.aimed(call, at: harness.target))
            })
            #expect(await silent.look() == .notRunning(isLost: false))
            #expect(!silent.pastesCommands)
            let now = opener(pasting(harness))
            _ = try running(await lookAndStart(now))
            #expect(now.pastesCommands)
            _ = try running(await now.look())
            #expect(!now.pastesCommands)
        }
    }

    /// Replaced by an older one after the look: nothing is sent. The next look knows it.
    @Test(arguments: [false, true])
    func aServerDowngradedAfterTheLookGetsNoSuchCommand(isHelper: Bool) async throws {
        try await withServer { harness in
            let downgraded = AsyncMailbox<Void>()
            let calls = pasting(harness) { downgraded.buffered.isEmpty }
            let project = Self.project(serve: Self.tabbed), opener = opener(calls)
            #expect(await opener.look() == .notRunning(isLost: false))
            let definition = try ProjectRunDefinition.make(project, pastesCommands: opener.pastesCommands)
            if isHelper { calls.replaceHelper(passesStartIDs: false) } else { downgraded.put(()) }
            #expect(await opener.start(definition, of: project) == .startOver)
            #expect(calls.starts.isEmpty && harness.provider.typed.isEmpty)
            #expect(await opener.look() == .notRunning(isLost: false))
            #expect(!opener.pastesCommands)
        }
    }

    /// The first copy got lost. An older server would type the second one as keys.
    @Test func aServerDowngradedDuringTheStartGetsNoSecondCopy() async throws {
        for (command, copies) in [(Self.tabbed, 1), ("make serve", 2)] {
            try await withServer { harness in
                let downgraded = AsyncMailbox<Void>()
                let calls = pasting(harness, starts: [.drop { downgraded.put(()) }]) { downgraded.buffered.isEmpty }
                let project = Self.project(serve: command), opener = opener(calls)
                #expect(await opener.look() == .notRunning(isLost: false))
                let definition = try ProjectRunDefinition.make(project, pastesCommands: opener.pastesCommands)
                let outcome = await opener.start(definition, of: project)
                #expect(calls.starts.count == copies)
                if copies == 1 {
                    guard case .unclear = outcome else {
                        Issue.record("expected no clear answer, got \(outcome)")
                        return
                    }
                    #expect(harness.provider.typed.isEmpty)
                } else {
                    #expect(harness.provider.typed == Self.typed)
                }
            }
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

    /// After a later write a place says where a Tab is now.
    @Test func labelsComeFromTheStartAndNotFromThePlaces() async throws {
        let lost: (RunArrangement) -> RunStatus = { arrangement in
            var run = RunningProjectFixtures.run(["a", "b", "new"].map { RunSlot(slot: $0, state: .lost) }, state: .lost)
            run.arrangement = arrangement.encoded()
            return run
        }
        func labels(_ arrangement: RunArrangement) async throws -> [String: String]? {
            let run = lost(arrangement)
            let calls = RunCallProxy { call in
                switch call {
                case .run: .success(.run(run))
                case .terminals: .success(.terminals([]))
                default: .failure(RunCallProxy.lost)
                }
            }
            let opener = opener(calls)
            #expect(await opener.look() == .notRunning(isLost: true))
            _ = await opener.startAgain(named: "Site", runsCommands: true)
            return try #require(calls.starts.first).slotLabels?.compactMapValues { $0[ProjectSlotRequest.slotLabel] }
        }
        var arrangement = RunArrangement(root: RunningProjectFixtures.terminals("b", "new", "a"), saved: ["a": .init(pane: 0, tab: 0), "b": .init(pane: 2, tab: 1), "gone": .init(pane: 3, tab: 0)])
        #expect(try await labels(arrangement) == ["a": "0.0", "b": "2.1"])
        // Nobody knows.
        arrangement.saved = [:]
        #expect(try await labels(arrangement) == nil)
        // From an older Batty, which wrote it at the start.
        arrangement = RunArrangement(root: RunningProjectFixtures.terminals("a", "b"))
        #expect(try await labels(arrangement) == ["a": "0.0", "b": "0.1"])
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
                Issue.record("expected the run")
                return
            }
            // It has the second one's id, so this is what the server answered to that.
            #expect(answer.started && answer.run.id == started.run.id)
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

    // MARK: - A server that knows a start by its id

    private func knowing(_ harness: EndToEndHarness, _ starts: RunCallProxy.Fate...) -> RunCallProxy {
        RunCallProxy(starts: starts, passesStartIDs: true) { await harness.call(Self.aimed($0, at: harness.target)) }
    }

    /// A Mac whose server is `first` until `restarted` has one.
    private func across(_ first: EndToEndHarness, _ restarted: AsyncMailbox<EndToEndHarness>, _ starts: RunCallProxy.Fate...) -> RunCallProxy {
        RunCallProxy(starts: starts, passesStartIDs: true) { call in
            let harness = restarted.buffered.first ?? first
            return await harness.call(Self.aimed(call, at: harness.target))
        }
    }

    private func opener(_ calls: any GatewayCalling, clock: any SchedulingClock = PollClock(), keeping kept: ProjectSentStarts,
                        unclear: AsyncMailbox<String> = AsyncMailbox()) -> ProjectRunOpener {
        ProjectRunOpener(projectID: RunningProjectFixtures.projectID, server: RemoteServerRef(pin: "", name: "loopback"), calls: calls, clientName: "batty",
                         clock: clock, sentStarts: kept) { unclear.put($0) }
    }

    private func withRunsFile(_ body: (URL) async throws -> Void) async throws {
        let folder = TestTemporaryDirectory.directory("runs")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder.appending(path: RunStore.fileName))
    }

    @Test func everyStartHasAnIDOfItsOwn() async throws {
        try await withServer { harness in
            let calls = knowing(harness), kept = ProjectSentStarts()
            for _ in 0..<2 {
                _ = try running(await lookAndStart(opener(calls, keeping: kept)))
                // An answer came, so the next open is another start.
                #expect(kept.isEmpty)
                await Self.endAll(harness)
            }
            let ids = calls.starts.compactMap(\.requestID)
            #expect(ids.count == 2 && Set(ids).count == 2 && ids.allSatisfy(CreateRequestID.isValid))
            #expect(harness.provider.typed == Self.typed + Self.typed)
            #expect(calls.kinds.filter { $0 == "info" }.count == 2)
        }
    }

    @Test func aStartWhoseAnswerIsLostTypesOnce() async throws {
        try await withServer { harness in
            // The server made it, and then two copies never arrive.
            let calls = knowing(harness, .loseAnswer {}, .drop, .drop)
            let clock = PollClock(), kept = ProjectSentStarts()
            let found = try running(await lookAndStart(opener(calls, clock: clock, keeping: kept)))
            #expect(found.startedHere && found.terminals.count == 3 && found.results.map(\.status) == [201, 201, 201])
            #expect(calls.starts.count == 4 && calls.starts.allSatisfy { $0 == calls.starts[0] })
            #expect(clock.polls == 2 && kept.isEmpty)
            #expect(calls.kinds.filter { $0 == "info" }.count == 4 && calls.kinds.suffix(2) == ["run", "terminals"])
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func twoCopiesAtTheSameTimeMakeOneRun() async throws {
        try await withServer { harness in
            let gate = TestTeardownReapGate(), provider = harness.provider
            provider.holdNextAnswer(at: gate)
            // The second copy arrives while the server still makes the terminals of the first one.
            let calls = RunCallProxy(starts: [.loseBeforeAnswer { _ = await provider.created.next() }], passesStartIDs: true) { call in
                let answer = Task { await harness.call(Self.aimed(call, at: harness.target)) }
                if case .runStart = call, provider.typed.count == 1 { gate.open() }
                return await answer.value
            }
            let found = try running(await lookAndStart(opener(calls)))
            gate.open()
            guard case .success(.runStarted(let first))? = await calls.lateAnswers.next() else {
                Issue.record("expected the first copy's answer")
                return
            }
            #expect(first.started && first.run.id == found.run.id && found.startedHere)
            #expect(calls.starts.count == 2 && provider.typed == Self.typed)
        }
    }

    @Test func aRepeatAfterTheProjectEndedStartsNothing() async throws {
        try await withServer { harness in
            let calls = knowing(harness, .loseAnswer { await Self.endAll(harness) }), kept = ProjectSentStarts()
            guard case .startedAndEnded(let run?) = try await lookAndStart(opener(calls, keeping: kept)) else {
                Issue.record("expected that it ended")
                return
            }
            #expect(run.state == .ended && calls.starts.count == 2 && kept.isEmpty)
            #expect(harness.provider.typed == Self.typed)
        }
    }

    @Test func aRepeatGetsTheTabsThatCouldNotStart() async throws {
        try await withServer { harness in
            let project = RunningProjectFixtures.project(tabs: [ProjectTab(title: "Server"), ProjectTab(title: "Tests", workingDirectory: "batty-no-such-folder")],
                                                         folder: "/", runs: true)
            let open = opener(knowing(harness, .loseAnswer {}))
            let found = try running(await lookAndStart(open, project))
            #expect(found.results.map(\.status) == [201, 400])
            let definition = try #require(open.sent?.definition)
            #expect(ProjectRunProblem.notStarted(found.results, of: definition, server: "loopback")?.title == "1 of 2 Tabs couldn't start on loopback: Tests.")
        }
    }

    /// Such an answer has no terminal for a Tab that was made.
    @Test func anAnswerFromDiskNamesNoTabAsFailed() async throws {
        try await withRunsFile { file in
            try await withServer(runsFile: file) { harness in
                let restarted = AsyncMailbox<EndToEndHarness>()
                let calls = across(harness, restarted, .loseAnswer {
                    do { restarted.put(try await EndToEndHarness(runs: true, runsFile: file, after: harness, keepsTerminals: true)) } catch { Issue.record(error) }
                })
                let open = opener(calls)
                let found = try running(await lookAndStart(open))
                #expect(found.startedHere && found.terminals.count == 3)
                #expect(found.results.count == 3 && found.results.allSatisfy { $0.status == 201 && $0.terminal == nil })
                let definition = try #require(open.sent?.definition)
                #expect(ProjectRunProblem.notStarted(found.results, of: definition, server: "loopback") == nil)
                #expect(calls.starts.count == 2 && harness.provider.typed == Self.typed)
                await restarted.buffered.first?.shutdown()
            }
        }
    }

    /// Also a repeat of a start that ended with the server's restart.
    @Test func aRepeatAfterARestartStartsNothing() async throws {
        try await withRunsFile { file in
            try await withServer(runsFile: file) { harness in
                let restarted = AsyncMailbox<EndToEndHarness>()
                let calls = across(harness, restarted, .loseAnswer {
                    do { restarted.put(try await EndToEndHarness(runs: true, runsFile: file, after: harness)) } catch { Issue.record(error) }
                })
                let kept = ProjectSentStarts()
                guard case .startedAndEnded(let run?) = try await lookAndStart(opener(calls, keeping: kept)) else {
                    Issue.record("expected that it ended")
                    return
                }
                #expect(run.state == .lost && calls.starts.count == 2 && kept.isEmpty)
                let next = try #require(restarted.buffered.first)
                #expect(next.provider.typed.isEmpty)
                // The next open is a new start.
                let open = opener(calls, keeping: kept)
                #expect(await open.look() == .notRunning(isLost: true))
                let project = Self.project()
                let reopened = try running(await open.start(try ProjectRunDefinition.make(project), of: project))
                #expect(reopened.startedHere)
                #expect(next.provider.typed == Self.typed)
                await next.shutdown()
            }
        }
    }

    @Test func aStartCutOffByARestartIsNotRepeated() async throws {
        try await withRunsFile { file in
            try await withServer(runsFile: file) { harness in
                let gate = TestTeardownReapGate(), restarted = AsyncMailbox<EndToEndHarness>()
                harness.provider.holdNextAnswer(at: gate)
                let calls = across(harness, restarted, .loseBeforeAnswer {
                    _ = await harness.provider.created.next()
                    do { restarted.put(try await EndToEndHarness(runs: true, runsFile: file, after: harness)) } catch { Issue.record(error) }
                })
                let kept = ProjectSentStarts()
                let outcome = try await lookAndStart(opener(calls, keeping: kept))
                #expect(outcome == .interrupted && kept.isEmpty)
                #expect(calls.starts.count == 2 && calls.kinds.suffix(2) == ["runStart", "terminals"])
                let next = try #require(restarted.buffered.first)
                #expect(next.provider.typed.isEmpty)
                // The next open starts it.
                let reopened = try running(await lookAndStart(opener(calls, keeping: kept)))
                #expect(reopened.startedHere)
                #expect(next.provider.typed == Self.typed)
                gate.open()
                _ = await calls.lateAnswers.next()
                await next.shutdown()
            }
        }
    }

    @Test func openingAgainAfterAnUnclearAnswerStartsOnce() async throws {
        try await withServer { harness in
            // None of the first open's copies arrives in time.
            let calls = knowing(harness, .drop, .drop, .drop, .drop, .drop, .drop)
            let kept = ProjectSentStarts(), unclear = AsyncMailbox<String>()
            let blindly = try await lookAndStart(opener(calls, keeping: kept, unclear: unclear))
            #expect(blindly == .unclear(RunCallProxy.lost))
            #expect(calls.starts.count == 6 && unclear.buffered.count == 1 && !kept.isEmpty)
            let again = opener(calls, keeping: kept)
            let started = try running(await lookAndStart(again))
            #expect(started.startedHere && kept.isEmpty)
            #expect(calls.starts.count == 7 && calls.starts.allSatisfy { $0 == calls.starts[0] })
            #expect(again.sent?.definition?.origins.map(\.slot) == started.run.slots.map(\.slot))
            // Everything ends, and then the first copy arrives after all.
            await Self.endAll(harness)
            guard case .success(.runStarted(let late)) = await harness.call(.runStart(harness.target, projectID: started.run.projectId, calls.starts[0])) else {
                Issue.record("expected the kept answer")
                return
            }
            #expect(late.run.id == started.run.id && harness.provider.typed == Self.typed)
        }
    }

    @Test func openingAgainAfterItEndedStartsItOnceMore() async throws {
        try await withServer { harness in
            // The server made it, and nothing it says after that arrives.
            let kept = ProjectSentStarts()
            let blind = RunCallProxy(starts: [.loseAnswer {}], passesStartIDs: true) { call in
                if !harness.provider.typed.isEmpty { return .failure(RunCallProxy.lost) }
                return await harness.call(Self.aimed(call, at: harness.target))
            }
            let unclear = try await lookAndStart(opener(blind, keeping: kept))
            #expect(unclear == .unclear(RunCallProxy.lost))
            await Self.endAll(harness)
            let mac = knowing(harness)
            let again = opener(mac, keeping: kept)
            guard case .startedAndEnded = try await lookAndStart(again) else {
                Issue.record("expected that it ended")
                return
            }
            #expect(again.hadEnded)
            #expect(mac.starts == blind.starts && harness.provider.typed == Self.typed && kept.isEmpty)
            let reopened = try running(await lookAndStart(opener(mac, keeping: kept)))
            #expect(reopened.startedHere)
            #expect(harness.provider.typed == Self.typed + Self.typed && mac.starts[0].requestID != mac.starts[1].requestID)
        }
    }

    @Test func aChangedProjectOpenedAgainGetsANewID() async throws {
        try await withServer { harness in
            let calls = knowing(harness, .drop, .drop, .drop, .drop, .drop, .drop), kept = ProjectSentStarts()
            _ = try await lookAndStart(opener(calls, keeping: kept))
            #expect(!kept.isEmpty)
            let reopened = try running(await lookAndStart(opener(calls, keeping: kept), Self.project(serve: "make other")))
            #expect(reopened.startedHere)
            #expect(calls.starts[0].requestID != calls.starts[6].requestID)
            #expect(harness.provider.typed == ["make other\n", "swift test\n"] && kept.isEmpty)
        }
    }

    @Test func aProjectFoundRunningForgetsTheID() async throws {
        try await withServer { harness in
            let blind = RunCallProxy(starts: [.loseAnswer {}], passesStartIDs: true) { call in
                if !harness.provider.typed.isEmpty { return .failure(RunCallProxy.lost) }
                return await harness.call(Self.aimed(call, at: harness.target))
            }
            let kept = ProjectSentStarts(), calls = knowing(harness)
            let blindly = try await lookAndStart(opener(blind, keeping: kept))
            #expect(blindly == .unclear(RunCallProxy.lost))
            _ = try running(await opener(calls, keeping: kept).look())
            #expect(kept.isEmpty)
            await Self.endAll(harness)
            let reopened = try running(await lookAndStart(opener(calls, keeping: kept)))
            #expect(reopened.startedHere)
        }
    }

    /// Belfry forgets the id 10 minutes after its answer.
    @Test func anExpiredIDIsNotSentAgain() async throws {
        let time = NowBox(EndToEndHarness.now)
        let harness = try await EndToEndHarness(runs: true, runsNow: { time.now })
        let clock = PollClock(), kept = ProjectSentStarts()
        let blind = RunCallProxy(starts: [.loseAnswer {}], passesStartIDs: true) { call in
            if !harness.provider.typed.isEmpty { return .failure(RunCallProxy.lost) }
            return await harness.call(Self.aimed(call, at: harness.target))
        }
        let blindly = try await lookAndStart(opener(blind, clock: clock, keeping: kept))
        #expect(blindly == .unclear(RunCallProxy.lost))
        await Self.endAll(harness)
        time.now += CreateRequestID.window
        _ = await clock.base.advance(by: .seconds(ProjectSentStart.limit))
        let calls = knowing(harness)
        let reopened = try running(await lookAndStart(opener(calls, clock: clock, keeping: kept)))
        #expect(reopened.startedHere)
        // The user opened it after a long time, and nothing of it ran.
        #expect(calls.starts[0].requestID != blind.starts[0].requestID)
        // With the old id the server would have started it too.
        await Self.endAll(harness)
        let late = await harness.call(.runStart(harness.target, projectID: RunningProjectFixtures.projectID.uuidString.lowercased(), blind.starts[0]))
        guard case .success(.runStarted(let answer)) = late else {
            Issue.record("expected a start")
            await harness.shutdown()
            return
        }
        #expect(answer.started && harness.provider.typed == Self.typed + Self.typed + Self.typed)
        await harness.shutdown()
    }

    /// The server may start it on the second copy, so nothing is sent once the time is up.
    @Test func afterEightMinutesNothingIsRepeated() async throws {
        try await withServer { harness in
            let clock = PollClock()
            let calls = knowing(harness, .loseAnswer { _ = await clock.base.advance(by: .seconds(ProjectSentStart.limit)) })
            let reopened = try running(await lookAndStart(opener(calls, clock: clock)))
            #expect(reopened.startedHere)
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    @Test func aServerWithoutTheCapabilityGetsNoRepeat() async throws {
        try await withServer { harness in
            let calls = RunCallProxy(starts: [.loseAnswer {}], passesStartIDs: true) { call in
                let answer = await harness.call(Self.aimed(call, at: harness.target))
                guard case .success(.info(var info)) = answer else { return answer }
                info.capabilities?.removeAll { $0 == ServerCapability.projectsRunsStartOnce }
                return .success(.info(info))
            }
            let reopened = try running(await lookAndStart(opener(calls)))
            #expect(reopened.startedHere)
            #expect(calls.starts.count == 1 && calls.kinds.suffix(4) == ["info", "runStart", "run", "terminals"])
        }
    }

    /// Its first copy went to a server that didn't know ids, so the new one can't tell the second one from another start.
    @Test func aServerUpdatedDuringTheStartGetsNoRepeat() async throws {
        try await withRunsFile { file in
            try await withServer(runsFile: file) { harness in
                let restarted = AsyncMailbox<EndToEndHarness>()
                let calls = RunCallProxy(starts: [.loseAnswer {
                    do {
                        // The older one has written no such file.
                        try FileManager.default.removeItem(at: file.deletingLastPathComponent().appending(path: RunStore.startsFileName))
                        restarted.put(try await EndToEndHarness(runs: true, runsFile: file, after: harness))
                    } catch {
                        Issue.record(error)
                    }
                }], passesStartIDs: true) { call in
                    let next = restarted.buffered.first
                    let answer = await (next ?? harness).call(Self.aimed(call, at: (next ?? harness).target))
                    guard next == nil, case .success(.info(var info)) = answer else { return answer }
                    info.capabilities?.removeAll { $0 == ServerCapability.projectsRunsStartOnce }
                    return .success(.info(info))
                }
                let outcome = try await lookAndStart(opener(calls))
                // This server keeps no records of its terminals, so it no longer says whose the lost run was.
                #expect(outcome == .unclear(RunCallProxy.lost))
                #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
                #expect(restarted.buffered.first?.provider.typed.isEmpty == true)
                await restarted.buffered.first?.shutdown()
            }
        }
    }

    /// The older one dropped the id.
    @Test func aHelperReplacedDuringTheStartGetsNoRepeat() async throws {
        try await withServer { harness in
            let proxy = AsyncMailbox<RunCallProxy>()
            let calls = RunCallProxy(starts: [.loseAnswer {
                await Self.endAll(harness)
                proxy.buffered.first?.replaceHelper(passesStartIDs: true)
            }]) { call in
                guard case .runStart(let target, let id, var request) = Self.aimed(call, at: harness.target) else {
                    return await harness.call(Self.aimed(call, at: harness.target))
                }
                if await proxy.buffered.first?.passesStartIDs() != true { request.requestID = nil }
                return await harness.call(.runStart(target, projectID: id, request))
            }
            proxy.put(calls)
            guard case .startedAndEnded = try await lookAndStart(opener(calls)) else {
                Issue.record("expected that it ended")
                return
            }
            #expect(calls.starts.count == 1 && harness.provider.typed == Self.typed)
        }
    }

    @Test func aStartIsNotKeptLongerThanItCanBeRepeated() async throws {
        try await withServer { harness in
            let clock = PollClock(), kept = ProjectSentStarts()
            let calls = knowing(harness, .drop, .drop, .drop, .drop, .drop, .drop)
            _ = try await lookAndStart(opener(calls, clock: clock, keeping: kept))
            let sent = try #require(kept[ProjectRunKey(projectID: RunningProjectFixtures.projectID, pin: ""), at: .init(clock)])
            _ = await clock.base.advance(by: .seconds(ProjectSentStart.limit))
            // A start of any other Project lets go of it.
            let other = ProjectSentStart(request: sent.request, source: sent.source, start: sent.start, sentAt: .init(clock))
            kept.note(other, for: ProjectRunKey(projectID: UUID(), pin: ""), at: .init(clock))
            #expect(kept.count == 1)
        }
    }

    @Test func cancellingKeepsTheID() async throws {
        try await withServer { harness in
            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            let calls = knowing(harness, .drop {
                reached.put(())
                _ = await go.next()
            })
            let kept = ProjectSentStarts(), project = Self.project()
            let open = opener(calls, keeping: kept)
            #expect(await open.look() == .notRunning(isLost: false) && kept.isEmpty)
            let definition = try ProjectRunDefinition.make(project)
            let sent = Task { await open.start(definition, of: project) }
            _ = await reached.next()
            #expect(!kept.isEmpty)
            sent.cancel()
            go.put(())
            #expect(await sent.value == .unclear(nil))
            #expect(calls.starts.count == 1 && !kept.isEmpty)
            let reopened = try running(await lookAndStart(opener(calls, keeping: kept)))
            #expect(reopened.startedHere)
            #expect(calls.starts.count == 2 && calls.starts[0] == calls.starts[1])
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

    /// One that hangs at each copy, on a server that knows starts by their ids.
    @Test func allCopiesOfAStartShareOneLimit() async throws {
        let info = ServerInfo(name: "loopback", serverVersion: "t", keyHash: "aa", capabilities: [ServerCapability.projectsRunsStartOnce])
        let hanging = AsyncMailbox<Void>()
        let calls = RunCallProxy(passesStartIDs: true) { call in
            switch call {
            case .info: return .success(.info(info))
            case .run: return .failure(.runRefused(RunRefusal(error: "no", code: BelfryErrorCode.notFound)))
            case .runStart:
                hanging.put(())
                await Self.never()
                return .failure(.gatewayUnavailable(reason: "cancelled"))
            default: return .success(.terminals([]))
            }
        }
        let clock = TestClock(), kept = ProjectSentStarts()
        let open = opener(calls, clock: clock, keeping: kept)
        #expect(await open.look() == .notRunning(isLost: false))
        let project = Self.project(), definition = try ProjectRunDefinition.make(project)
        let start = Task { await open.start(definition, of: project) }
        for limit in [ProjectRunOpener.startLimit, ProjectRunOpener.repeatLimit - ProjectRunOpener.startLimit] {
            _ = await hanging.next()
            guard await clock.waitForSleepers(1) else {
                Issue.record("no time limit")
                start.cancel()
                return
            }
            #expect(await clock.advance(by: limit - .seconds(1)) == 0)
            #expect(await clock.advance(by: .seconds(1)) == 1)
        }
        // The pause before the next copy, for which there is no time left.
        guard await clock.waitForSleepers(1) else {
            Issue.record("no pause")
            start.cancel()
            return
        }
        _ = await clock.advance(by: ProjectRunOpener.pollInterval)
        #expect(await start.value == .unclear(ProjectRunOpenState.noAnswer))
        #expect(calls.starts.count == 2 && calls.kinds.suffix(2) == ["run", "terminals"] && !kept.isEmpty)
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
