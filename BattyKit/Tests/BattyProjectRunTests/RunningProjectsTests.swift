// RunningProjectsTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import Testing

/// A Mac with no Project saved, its store and registry, and two scripted servers.
@MainActor
private final class RunningProjectsWorld {
    nonisolated static let project = UUID(uuidString: "6F1C1D2A-6E43-4C49-9C1B-8F6A3C2E4B10")!
    nonisolated static let me = "cc33"

    let f: RemoteCreateFixture
    let answers = FakeTargetedGatewayCalls()
    let calls: RunCallProxy
    let hook = RunCallHook()
    /// The registry's times, and those of the questions about runs.
    let clock = TestClock(), waits = TestClock()
    var store: AppStateStore { f.store }
    var registry: RemoteTerminalRegistry { store.remoteTerminalRegistry }
    var projects: RunningProjects { store.runningProjects }

    init(projectRuns: Bool = true, servers: [GatewayPairedServer] = [RemoteCreateFixture.gordon, RemoteCreateFixture.joe], localKeys: Set<String> = []) async {
        let (answers, hook) = (answers, hook)
        calls = RunCallProxy { call in
            if let answer = await hook.body?(call) { return answer }
            do throws(GatewayCallError) { return .success(try await answers.call(call)) } catch { return .failure(error) }
        }
        f = RemoteCreateFixture(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: projectRuns), servers: servers)
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x",
                                              defaults: f.defaults, localKeyHashes: { localKeys })
        await directory.refreshLocalServerKeys()
        directory.replace(with: servers)
        store.remoteServerDirectory = directory
        store.remoteCalls = calls
        store.remoteListWaitClock = waits
        let clock = clock
        store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: clock, wakeCenter: NotificationCenter(), uptime: { clock.now.timeIntervalSince1970 })
        for server in servers {
            answers.answer("device", pin: server.pin, with: .success(.device(DeviceInfo(deviceName: "Mac", keyHash: Self.me, permissions: ["controlOwn"]))))
            list([], pin: server.pin)
            runs([], pin: server.pin)
        }
    }

    func list(_ terminals: [TerminalInfo], pin: String = "aa11") { answers.answer("terminals", pin: pin, with: .success(.terminals(terminals))) }
    func runs(_ runs: [RunSummary], pin: String = "aa11") { answers.answer("runs", pin: pin, with: .success(.runs(RunList(runs: runs)))) }

    /// This Mac's own, in the run `run`; one with no run when nil.
    static func terminal(_ id: String = "t1", run: String? = "run", state: TerminalState = .running) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, state: state, creator: .device(name: "Mac", keyHash: me),
                     client: BelfryTerminalTags.currentClientName,
                     labels: run.map { [ProjectRuns.runLabel: $0, ProjectRuns.projectLabel: project.uuidString.lowercased(), ProjectRuns.slotLabel: "a"] } ?? [:])
    }

    static func run(_ id: String = "run", of project: UUID = project, state: RunState = .running) -> RunSummary {
        RunningProjectRowFixtures.run(project.uuidString.lowercased(), run: id, state: state, running: state == .running ? 1 : 0)
    }

    /// The questions about runs so far, by server.
    var asked: [String] { calls.calls.filter { $0.kind == "runs" }.compactMap { $0.target?.pin } }
    var rows: [String] { store.remoteServerDirectory.servers.flatMap { projects.server($0.pin)?.rows ?? [] }.map(\.runID) }

    /// The server gives its list, as at a launch or with a poll, and what is asked because of it is answered.
    func poll(_ pins: [String] = ["aa11"]) async {
        await registry.refresh(pins: pins)
        await settle()
    }

    func settle() async {
        for _ in 0..<5 {
            for server in store.remoteServerDirectory.servers {
                await awaitTaskBounded(projects.question(server.pin).map { question in Task { _ = await question.value } })
            }
        }
    }

    /// Lets a drop's 30 seconds pass; its list then comes.
    func passThirtySeconds() async throws {
        let wait = try #require(registry.dropTasks["aa11"])
        #expect(await clock.waitForSleepers(2))
        await clock.advance(by: .seconds(30))
        await awaitTaskBounded(wait)
        await settle()
    }

    func tearDown() {
        registry.stop()
        for window in store.windows { window.tearDownAllPaneContent() }
        f.tearDown()
    }
}

/// The list of what runs on the paired servers (#1133), with every question counted.
@MainActor
struct RunningProjectsTests {
    private typealias World = RunningProjectsWorld
    private static let away = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, message: "")

    // MARK: - While the picker is open

    @Test func oneRequestForEachServer() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.runs([World.run()])
        let picker = Task { await w.projects.refreshWhileOpen() }
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        #expect(w.asked.sorted() == ["aa11", "bb22"] && w.rows == ["run"])
        #expect(w.projects.server("bb22") == .init(status: .answered))
        #expect(await w.waits.waitForSleepers(1))
        #expect(w.waits.pendingCount == 1)
        #expect(await w.waits.advance(by: .seconds(14)) == 0)
        #expect(w.asked.count == 2)
        #expect(await w.waits.advance(by: .seconds(1)) == 1)
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        #expect(w.asked.count == 4)
        picker.cancel()
        await awaitTaskBounded(picker)
        #expect(w.calls.kinds.allSatisfy { $0 == "runs" } && w.waits.pendingCount == 0)
    }

    @Test func aSlowServerHoldsUpNoOther() async throws {
        let w = await World()
        defer { w.tearDown() }
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs(let target) = call, target.pin == "aa11" { await gate.enterAndWait() }
            return nil
        }
        w.runs([World.run()])
        w.runs([World.run("other")], pin: "bb22")
        let picker = Task { await w.projects.refreshWhileOpen() }
        await gate.waitUntilEntered()
        await awaitTaskBounded(w.projects.question("bb22").map { question in Task { _ = await question.value } })
        #expect(w.projects.server("bb22")?.rows.map(\.runID) == ["other"] && w.projects.server("aa11") == nil)
        // After 10 seconds nobody waits for it any more.
        let slow = try #require(w.projects.question("aa11"))
        #expect(await w.waits.waitForSleepers(1))
        await w.waits.advance(by: .seconds(10))
        #expect(await slow.value == .failure(ProjectRunOpenState.noAnswer))
        #expect(w.projects.server("aa11") == .init(status: .unknown))
        gate.open()
        picker.cancel()
        await awaitTaskBounded(picker)
    }

    @Test func aServerWithoutRunsIsNotAsked() async throws {
        let old = GatewayPairedServer(pin: "aa11", name: "gordon", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil,
                                      shortName: "gordon", details: GatewayServerDetails(serverVersion: "0.3.0", platform: nil, capabilities: ["terminals.status"], learnedAt: .distantPast))
        let w = await World(servers: [old, RemoteCreateFixture.joe])
        defer { w.tearDown() }
        // This one says so only when it is asked.
        w.answers.answer("runs", pin: "bb22", with: .failure(.belfry(.http(status: 404, message: ""))))
        let picker = Task { await w.projects.refreshWhileOpen() }
        for _ in 0..<3 {
            #expect(await w.waits.waitForSleepers(1))
            await w.settle()
            await w.waits.advance(by: .seconds(15))
        }
        #expect(w.asked == ["bb22"])
        #expect(w.projects.server("bb22") == .init(status: .noRuns) && w.projects.server("aa11") == nil)
        picker.cancel()
        await awaitTaskBounded(picker)
        // Its Belfry was updated: its own list says so.
        w.list([World.terminal()])
        w.runs([World.run()])
        await w.poll()
        #expect(w.rows == ["run"] && w.asked == ["bb22", "aa11"])
    }

    // MARK: - In the picker

    @Test func thePickerReadsTheLastAnswers() async throws {
        let w = await World()
        defer { w.tearDown() }
        #expect(w.store.projectPickerServers().isEmpty)
        w.runs([World.run()], pin: "bb22")
        let picker = Task { await w.store.askForRunningProjects(for: w.store.windows[0]) }
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        // By name, and one that has nothing is there too, for "not running".
        #expect(w.store.projectPickerServers().map(\.name) == ["gordon", "joe"])
        #expect(w.store.projectPickerServers().map { $0.rows.map(\.runID) } == [[], ["run"]] && w.store.projectPickerServers().map(\.hadRuns) == [false, true])
        #expect(w.asked.count == 2 && w.store.projectPickerServers().allSatisfy { $0.openHere.isEmpty })
        // The sheet closes.
        picker.cancel()
        await awaitTaskBounded(picker)
        await w.waits.advance(by: .seconds(60))
        #expect(w.asked.count == 2 && w.waits.pendingCount == 0)
        // It ended, and then the server can't be reached: something may be missing.
        w.runs([], pin: "bb22")
        _ = await w.projects.ask("bb22").value
        w.answers.answer("runs", pin: "bb22", with: .failure(Self.away))
        _ = await w.projects.ask("bb22").value
        #expect(w.store.projectPickerServers().last == ProjectPickerServer(pin: "bb22", name: "joe", status: .unknown, hadRuns: true))
    }

    @Test func openOnRemoteAsksNothing() async throws {
        let w = await World()
        defer { w.tearDown() }
        let window = w.store.windows[0]
        w.store.presentProjectPicker(in: window, onServer: true)
        #expect(window.projectPickerOnServer)
        await w.store.askForRunningProjects(for: window)
        #expect(w.asked.isEmpty)
    }

    @Test func withTheFlagOffThePickerAsksAndHasNothing() async throws {
        let w = await World(projectRuns: false)
        defer { w.tearDown() }
        w.runs([World.run()])
        await w.store.askForRunningProjects(for: w.store.windows[0])
        w.store.signInForRunningProjects(pin: "aa11")
        #expect(w.calls.calls.isEmpty && w.store.projectPickerServers().isEmpty && w.store.remoteSignInTask == nil)
    }

    /// The page comes from the button only, and what runs is asked after it.
    @Test(arguments: [true, false])
    func signInFromThePickerAsksAgain(staysUp: Bool) async throws {
        let w = await World(servers: [RemoteSignInPreflightFixtures.boundGordon])
        defer { w.tearDown() }
        let kit = SignInKit()
        w.store.accountSignIn = kit.store
        let needed = GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "gordon", recent: false, appUnavailable: false)
        w.answers.answer("runs", pin: "aa11", with: .failure(.signInRequired(needed)))
        let window = w.store.windows[0]
        window.projectPickerShown = true
        let picker = Task { await w.store.askForRunningProjects(for: window) }
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        #expect(w.store.projectPickerServers().map(\.status) == [.signInRequired] && kit.presenter.urls.isEmpty)
        let asked = w.asked.count
        w.runs([World.run()])
        kit.presenter.holds = true
        w.store.signInForRunningProjects(pin: "aa11")
        _ = await kit.presenter.shown.next()
        if !staysUp {
            window.projectPickerShown = false
            picker.cancel()
        }
        kit.presenter.release.put(true)
        #expect(await w.store.remoteSignInTask?.value == true)
        #expect(kit.presenter.urls.count == 1 && w.asked.count == asked + (staysUp ? 1 : 0) && w.rows == (staysUp ? ["run"] : []))
        picker.cancel()
        await awaitTaskBounded(picker)
    }

    // MARK: - With the terminal list

    @Test func nothingIsAskedWithoutAPickerOrANewRun() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal(run: nil), World.terminal("ended", state: .exited(code: 0))])
        w.store.startRemoteTerminalRegistry()
        await awaitTaskBounded(w.registry.launchTask)
        for _ in 0..<5 { await w.poll(["aa11", "bb22"]) }
        w.registry.noteWake()
        await awaitTaskBounded(w.registry.eventTask)
        #expect(w.asked.isEmpty && Set(w.calls.kinds).subtracting(["info"]) == ["terminals", "device"])
        #expect(w.projects.server("aa11") == nil, "not asked is not the same as nothing runs")
        #expect(w.waits.pendingCount == 0)
    }

    @Test func aRunNamedByTheTerminalListIsAskedAboutOnce() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal(), World.terminal("t2")])
        w.runs([World.run()])
        for _ in 0..<4 { await w.poll() }
        #expect(w.asked == ["aa11"] && w.rows == ["run"])
        // Another one starts.
        let other = World.run("second", of: UUID())
        w.list([World.terminal(), World.terminal("t3", run: "second")])
        w.runs([World.run(), other])
        for _ in 0..<4 { await w.poll() }
        #expect(w.asked.count == 2 && Set(w.rows) == ["run", "second"])
        // The first one ends.
        w.list([World.terminal(state: .exited(code: 0)), World.terminal("t3", run: "second")])
        w.runs([World.run(state: .ended), other])
        for _ in 0..<4 { await w.poll() }
        #expect(w.asked.count == 3 && w.rows == ["second"])
    }

    // MARK: - Lists that nobody asked for

    @Test func aNewRunIsAskedAboutAtOnce() async throws {
        let w = await World()
        defer { w.tearDown() }
        await w.poll()
        #expect(w.asked.isEmpty)
        w.runs([World.run()])
        w.registry.take([World.terminal()], pin: "aa11")
        await w.settle()
        #expect(w.asked == ["aa11"] && w.rows == ["run"])
        for _ in 0..<5 { w.registry.take([World.terminal()], pin: "aa11") }
        await w.settle()
        #expect(w.asked.count == 1)
        w.runs([])
        w.registry.take([World.terminal(state: .exited(code: 0))], pin: "aa11")
        await w.settle()
        #expect(w.asked.count == 2 && w.rows.isEmpty, "so is one that is gone")
    }

    @Test func anUnansweredQuestionIsAskedOnceAMinute() async throws {
        let w = await World()
        defer { w.tearDown() }
        await w.poll()
        w.answers.answer("runs", pin: "aa11", with: .failure(Self.away))
        for _ in 0..<5 {
            w.registry.take([World.terminal()], pin: "aa11")
            await w.settle()
        }
        #expect(w.asked.count == 1)
        w.clock.setWallClock(w.clock.now.addingTimeInterval(60))
        for _ in 0..<5 {
            w.registry.take([World.terminal()], pin: "aa11")
            await w.settle()
        }
        #expect(w.asked.count == 2)
    }

    @Test func aLabelWithoutARunIsNotAskedAboutAgain() async throws {
        let w = await World()
        defer { w.tearDown() }
        // A program's own labels never make a row.
        w.list([World.terminal(run: "made up")])
        for _ in 0..<4 { await w.poll() }
        #expect(w.asked == ["aa11"] && w.projects.server("aa11") == .init(status: .answered))
        w.list([World.terminal(run: "made up"), World.terminal("t2")])
        w.runs([World.run()])
        for _ in 0..<4 { await w.poll() }
        #expect(w.asked.count == 2 && w.rows == ["run"])
    }

    /// The run starts while the question is on its way.
    @Test func aRunThatStartsMeanwhileIsAskedAboutAfterwards() async throws {
        let w = await World()
        defer { w.tearDown() }
        let gate = AsyncGate()
        w.hook.body = { call in
            guard case .runs = call else { return nil }
            w.hook.body = nil
            await gate.enterAndWait()
            return .success(.runs(RunList(runs: [World.run()])))
        }
        w.list([World.terminal()])
        await w.registry.refresh(pins: ["aa11"])
        await gate.waitUntilEntered()
        let second = UUID()
        w.list([World.terminal(), World.terminal("t2", run: "second")])
        w.runs([World.run(), World.run("second", of: second)])
        await w.registry.refresh(pins: ["aa11"])
        #expect(w.asked.count == 1)
        gate.open()
        await w.settle()
        #expect(w.asked.count == 2 && Set(w.rows) == ["run", "second"])
    }

    /// A launch of a Mac whose Sessions show a run is in `RunRestoreTests`.
    @Test func aLaunchAsksForRunsOnce() async throws {
        let w = await World()
        defer { w.tearDown() }
        for pin in ["aa11", "bb22"] {
            w.list([World.terminal(pin)], pin: pin)
            w.runs([World.run()], pin: pin)
        }
        w.store.startRemoteTerminalRegistry()
        await awaitTaskBounded(w.registry.launchTask)
        await w.settle()
        #expect(w.asked.sorted() == ["aa11", "bb22"] && w.rows.count == 2)
        // The picker opens while nothing changed: one more for each.
        let picker = Task { await w.projects.refreshWhileOpen() }
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        #expect(w.asked.count == 4)
        picker.cancel()
        await awaitTaskBounded(picker)
    }

    // MARK: - No answer

    @Test func anUnreachableServerIsNotShownAsNotRunning() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal()])
        w.runs([World.run()])
        await w.poll()
        w.answers.answer("runs", pin: "aa11", with: .failure(Self.away))
        await awaitTaskBounded(Task { _ = await w.projects.ask("aa11").value })
        #expect(w.projects.server("aa11")?.status == .unknown && w.rows == ["run"])
        let needed = GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "gordon", recent: false, appUnavailable: false)
        w.answers.answer("runs", pin: "aa11", with: .failure(.signInRequired(needed)))
        await awaitTaskBounded(Task { _ = await w.projects.ask("aa11").value })
        #expect(w.projects.server("aa11")?.status == .signInRequired && w.rows == ["run"])
        #expect(w.store.remoteSignInTask == nil)
        // It is asked again with its next list, and only then.
        let count = w.asked.count
        w.runs([])
        await w.poll()
        await w.poll()
        #expect(w.asked.count == count + 1 && w.projects.server("aa11") == .init(status: .answered))
        // One that was never reached has nothing to show, which isn't "nothing runs" either.
        w.answers.answer("runs", pin: "bb22", with: .failure(Self.away))
        await awaitTaskBounded(Task { _ = await w.projects.ask("bb22").value })
        #expect(w.projects.server("bb22") == .init(status: .unknown))
    }

    @Test func anUnpairedServerIsForgotten() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.store.startRemoteTerminalRegistry()
        w.list([World.terminal()])
        w.runs([World.run()])
        await w.poll()
        #expect(w.rows == ["run"])
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs(let target) = call, target.pin == "aa11" { await gate.enterAndWait() }
            return nil
        }
        let late = w.projects.ask("aa11")
        await gate.waitUntilEntered()
        w.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.joe])
        #expect(w.projects.server("aa11") == nil)
        gate.open()
        _ = await late.value
        w.hook.body = nil
        w.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.gordon])
        #expect(w.projects.server("aa11") == nil, "the late answer isn't kept")
        // The gate closes.
        await awaitTaskBounded(w.registry.launchTask)
        await w.settle()
        #expect(w.rows == ["run"])
        w.store.remoteServerDirectory.clear()
        w.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.gordon])
        #expect(w.projects.server("aa11") == nil)
        await awaitTaskBounded(w.registry.launchTask)
    }

    @Test func thisMacsOwnBelfryIsNotAsked() async throws {
        let w = await World(localKeys: ["aa11"])
        defer { w.tearDown() }
        w.list([World.terminal()])
        w.runs([World.run()])
        await w.poll(["aa11", "bb22"])
        let picker = Task { await w.projects.refreshWhileOpen() }
        #expect(await w.waits.waitForSleepers(1))
        await w.settle()
        #expect(w.asked == ["bb22"] && w.projects.server("aa11") == nil)
        picker.cancel()
        await awaitTaskBounded(picker)
    }

    @Test func anEqualAnswerWritesNothing() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.runs([World.run()])
        _ = await w.projects.ask("aa11").value
        let changes = AsyncMailbox<Bool>()
        withObservationTracking { _ = w.projects.server("aa11") } onChange: { changes.put(true) }
        _ = await w.projects.ask("aa11").value
        w.projects.dropUnpaired()
        #expect(changes.buffered.isEmpty)
        w.runs([])
        _ = await w.projects.ask("aa11").value
        #expect(changes.buffered.count == 1)
    }

    @Test func withTheFlagOffNothingIsAsked() async throws {
        let w = await World(projectRuns: false)
        defer { w.tearDown() }
        w.list([World.terminal()])
        w.runs([World.run()])
        w.store.startRemoteTerminalRegistry()
        await awaitTaskBounded(w.registry.launchTask)
        await w.projects.refreshWhileOpen()
        try await w.passThirtySeconds()
        w.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.gordon])
        await awaitTaskBounded(w.registry.launchTask)
        #expect(Set(w.calls.kinds) == ["terminals", "device"] && w.projects.server("aa11") == nil)
        #expect(w.registry.dropped == ["aa11": ["t1"]] && w.registry.summary().tint == .warning)
        w.store.remoteServerDirectory.clear()
    }

    // MARK: - The Remote Terminals icon

    @Test func aDetachedProjectShowsNoWarning() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal(), World.terminal("alone", run: nil)])
        w.runs([World.run()])
        await w.poll()
        try await w.passThirtySeconds()
        // The other one still warns, and the list and its count stay as they are.
        #expect(w.registry.dropped == ["aa11": ["alone"]] && w.registry.summary().tint == .warning)
        #expect(w.registry.summary().disconnected == 2)
        w.list([World.terminal()])
        await w.poll()
        #expect(w.registry.dropped.isEmpty && w.registry.summary().tint == .plain && w.registry.summary().disconnected == 1)
        // Also while the server can't say what runs: its last answer had it.
        w.answers.answer("runs", pin: "aa11", with: .failure(Self.away))
        _ = await w.projects.ask("aa11").value
        await w.poll()
        #expect(w.registry.summary().tint == .plain)
    }

    /// Another Mac started the Project, and this app added a terminal to it before.
    @Test func aRunLeftByAnotherMacShowsNoWarning() async throws {
        let w = await World()
        defer { w.tearDown() }
        var theirs = World.terminal("theirs")
        theirs.creator = .device(name: "MacBook", keyHash: "other")
        w.list([theirs, World.terminal()])
        w.runs([World.run()])
        await w.poll()
        try await w.passThirtySeconds()
        #expect(w.registry.dropped.isEmpty && w.registry.summary().tint == .plain && w.asked == ["aa11"])
    }

    enum Unlisted: CaseIterable { case noRun, over, otherProject, noAnswer, oldServer }

    /// Nothing else would show the terminal.
    @Test(arguments: Unlisted.allCases)
    private func aTerminalWhoseRunIsGoneStillWarns(_ why: Unlisted) async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal()])
        switch why {
        case .noRun: w.runs([])
        case .over: w.runs([World.run(state: .ended)])
        case .otherProject: w.runs([World.run(of: UUID())])
        case .noAnswer: w.answers.answer("runs", pin: "aa11", with: .failure(Self.away))
        case .oldServer: w.answers.answer("runs", pin: "aa11", with: .failure(.belfry(.http(status: 404, message: ""))))
        }
        await w.poll()
        #expect(w.registry.summary().tint == .plain)
        try await w.passThirtySeconds()
        #expect(w.registry.dropped == ["aa11": ["t1"]] && w.registry.summary().tint == .warning)
        // A question on its way doesn't take the warning away, and an answer that has the run does.
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs = call { await gate.enterAndWait() }
            return nil
        }
        w.runs([World.run()])
        let question = w.projects.ask("aa11")
        await gate.waitUntilEntered()
        w.registry.noteRunsAnswered()
        #expect(w.registry.summary().tint == .warning)
        gate.open()
        _ = await question.value
        #expect(w.registry.summary().tint == .plain)
    }

    /// The first question about it is slow: no orange flash before its answer.
    @Test func aRunThatIsBeingAskedAboutDoesNotCountYet() async throws {
        let w = await World()
        defer { w.tearDown() }
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs = call { await gate.enterAndWait() }
            return nil
        }
        w.list([World.terminal()])
        await w.registry.refresh(pins: ["aa11"])
        await gate.waitUntilEntered()
        let wait = try #require(w.registry.dropTasks["aa11"])
        #expect(await w.clock.waitForSleepers(2))
        await w.clock.advance(by: .seconds(30))
        await awaitTaskBounded(wait)
        #expect(w.registry.dropped.isEmpty && w.registry.summary().tint == .plain)
        gate.open()
        await w.settle()
        #expect(w.registry.dropped == ["aa11": ["t1"]] && w.registry.summary().tint == .warning)
    }

    /// The answer at launch was lost. The next question is on its way when the 30 seconds are over.
    @Test func aLostFirstAnswerShowsNoWarningMeanwhile() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal()])
        w.answers.answer("runs", pin: "aa11", with: .failure(Self.away))
        await w.poll()
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs = call { await gate.enterAndWait() }
            return nil
        }
        w.runs([World.run()])
        let wait = try #require(w.registry.dropTasks["aa11"])
        #expect(await w.clock.waitForSleepers(2))
        await w.clock.advance(by: .seconds(30))
        await awaitTaskBounded(wait)
        await gate.waitUntilEntered()
        #expect(w.registry.dropped.isEmpty && w.registry.summary().tint == .plain)
        gate.open()
        await w.settle()
        #expect(w.registry.dropped.isEmpty && w.asked.count == 2)
    }

    /// Another Mac started the Project again with the terminals that ran, so they name another run.
    @Test func aTerminalWithANewRunShowsNoWarningMeanwhile() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.list([World.terminal()])
        w.runs([World.run()])
        await w.poll()
        try await w.passThirtySeconds()
        #expect(w.registry.dropped.isEmpty)
        let gate = AsyncGate()
        w.hook.body = { call in
            if case .runs = call { await gate.enterAndWait() }
            return nil
        }
        w.list([World.terminal(run: "second")])
        w.runs([World.run("second")])
        await w.registry.refresh(pins: ["aa11"])
        await gate.waitUntilEntered()
        #expect(w.registry.dropped.isEmpty && w.registry.summary().tint == .plain)
        gate.open()
        await w.settle()
        #expect(w.registry.dropped.isEmpty && w.rows == ["second"])
    }

    /// The first answer about a run can be older than the list that no longer names it.
    @Test func aRunThatEndsWhileItIsAskedAboutKeepsNoRow() async throws {
        let w = await World()
        defer { w.tearDown() }
        let gate = AsyncGate()
        w.hook.body = { call in
            guard case .runs = call else { return nil }
            w.hook.body = nil
            await gate.enterAndWait()
            return .success(.runs(RunList(runs: [World.run()])))
        }
        w.list([World.terminal()])
        await w.registry.refresh(pins: ["aa11"])
        await gate.waitUntilEntered()
        w.list([World.terminal(state: .exited(code: 0))])
        await w.registry.refresh(pins: ["aa11"])
        gate.open()
        await w.settle()
        #expect(w.rows.isEmpty && w.asked.count == 2)
        await w.poll()
        #expect(w.asked.count == 2)
    }

    /// A program can give its own terminal every label of a run that is listed.
    @Test func aProgramsOwnTerminalIsNotOfTheProject() async throws {
        let w = await World()
        defer { w.tearDown() }
        w.runs([World.run()])
        _ = await w.projects.ask("aa11").value
        var programs = World.terminal()
        #expect(w.store.isOfListedProject(programs, pin: "aa11") && w.store.isLabelledRunMember(programs.placementLabels))
        programs.creator = .local(client: "belfry")
        #expect(!w.store.isOfListedProject(programs, pin: "aa11") && !w.store.isLabelledRunMember(programs.placementLabels))
    }
}
