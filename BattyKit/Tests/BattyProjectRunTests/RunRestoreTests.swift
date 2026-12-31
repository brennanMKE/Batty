// RunRestoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// Lets a test act, or answer, when a call is sent.
nonisolated final class RunCallHook: @unchecked Sendable {
    typealias Body = @MainActor @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>?
    private let lock = NSLock()
    private var current: Body?
    var body: Body? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// A Mac with the Project "Batty" on one or more servers, over any number of
/// launches. The Tabs have scripted channels; every other call goes to the
/// server with that pin.
@MainActor
final class RunRestoreWorld: RunCallWaits {
    let first: ProjectRunOpenWorld
    let hook = RunCallHook()
    let calls: RunCallProxy
    /// What the relaunched stores measure their limits with, so a busy Mac reaches none (#1322).
    let limits = TestClock()
    private(set) var requests: [RemoteTabSpec] = []
    private(set) var channels: [String: FakeRemoteChannel] = [:]
    /// One channel for all Tabs of the next launches, and what they ask through.
    var sharedChannel: (channel: FakeRemoteChannel, controls: RemoteControlRegistry)?
    private var launches: [AppStateStore] = []

    init(pin: String, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs, _ forward: @escaping @Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>) throws {
        self.pin = pin
        let hook = hook
        calls = RunCallProxy { call in
            if let answer = await hook.body?(call) { return answer }
            return await forward(call)
        }
        first = try ProjectRunOpenWorld(pin: pin, tabs: tabs, calls: calls)
    }

    convenience init(_ harness: EndToEndHarness, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs) throws {
        try self.init(pin: harness.target.pin, tabs: tabs) { await harness.call($0) }
    }

    var store: AppStateStore { launches.last ?? first.store }
    var id: UUID { first.id }
    var remote: ProjectRemote { first.remote }
    let pin: String
    var servers: [String] { store.remoteServerDirectory.servers.map(\.pin) }
    var session: SessionRuntime {
        get throws { try #require(store.windows.flatMap(\.sessions).first { $0.projectID == id }) }
    }
    var window: WindowRuntime { get throws { try #require(store.windows.first { $0.sessions.contains { $0.projectID == id } }) } }

    /// Starts the Project as a click does.
    @discardableResult
    func open() async throws -> SessionRuntime {
        try #require(await first.open(answer: .run(rememberApproval: true))).get().session
    }

    func file() throws -> Data {
        try HostLayoutSnapshot.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout, unsent: store.unsentArrangement(of:)).encoded()
    }

    /// Quits and starts Batty. No server has answered yet.
    @discardableResult
    func relaunch(_ data: Data? = nil, projectRuns: Bool = true, remoteTerminals: Bool = true) throws -> SessionRuntime? {
        let old = store
        guard case .loaded(let snapshot, losses: 0) = HostLayoutSnapshot.load(try data ?? file()) else { throw CancellationError() }
        old.remoteTerminalRegistry.stop()
        old.remoteServerDirectory.onLoaded = nil
        first.f.defaults.set(remoteTerminals, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        requests = []
        channels = [:]
        func spec(_ server: RemoteServerRef, _ request: RemoteTerminalRequest) -> RemoteTabSpec {
            let channel = sharedChannel?.channel ?? FakeRemoteChannel()
            if let id = request.reopenedTerminalID { channels[id] = channel } else if case .runMember(let id) = request { channels[id] = channel }
            var spec = RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
            spec.controls = sharedChannel?.controls
            requests.append(spec)
            return spec
        }
        let next = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: first.f.defaults,
            projectsFileURL: first.f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: projectRuns), layoutSnapshot: snapshot,
            remoteRestoreSpec: { spec($0, $1) })
        next.isBattyActiveProvider = { false }
        // Before `runningProjects` is first used: it keeps the clock it is made with.
        next.remoteListWaitClock = limits
        next.projectRunClock = PollClock()
        next.arrangementClock = TestClock()
        next.remoteServerDirectory = first.f.directory
        next.remoteCalls = calls
        next.remoteTabSpecFactory = { spec($0, $1) }
        next.remoteTerminalRegistry = next.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: NotificationCenter())
        next.refreshRemoteHomes()
        launches.append(next)
        return next.windows.flatMap(\.sessions).first { $0.projectID == id }
    }

    /// The Remote Terminals list asks its servers, as at a launch and with each poll.
    func answer() async {
        await store.remoteTerminalRegistry.refresh(pins: servers)
        await runsAnswered()
    }

    /// Every list that something caused before has landed, with what followed. One that the server gave
    /// before a change can land after it, and a check then finds nothing new.
    func settled() async {
        while let task = store.remoteTerminalRegistry.eventTasks.values.first {
            guard await finish(task) else {
                Issue.record("a list didn't land")
                return
            }
        }
        await runsAnswered()
    }

    /// A check of `session` with a list from now.
    func check(_ session: SessionRuntime) async {
        await settled()
        session.isRunCheckDue = true
        await answer()
    }

    /// The questions about runs that the list caused, and the checks that share them.
    private func runsAnswered() async {
        for pin in servers {
            await finish(store.runningProjects.question(pin).map { question in Task { _ = await question.value } })
        }
        for task in store.runCheckTasks.values { await finish(task) }
    }

    /// As ⌘W, with the list that is asked for because of it.
    func close(_ tab: TabRuntime) async {
        store.closeTab(id: tab.id)
        await finish(store.remoteTerminalRegistry.eventTask)
        await runsAnswered()
    }

    /// The calls of `body`, by kind.
    /// Without `info`, which an older server is asked now and then (`RemoteTerminalPushTests`).
    func asked(_ body: () async throws -> Void) async rethrows -> [String: Int] {
        let before = calls.calls.count
        try await body()
        return Dictionary(calls.kinds.dropFirst(before).filter { $0 != "info" }.map { ($0, 1) }, uniquingKeysWith: +)
    }

    func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

    func update(_ session: SessionRuntime) throws -> (project: Project, conflicts: Set<ProjectRebaseGroup>) {
        var draft = SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)
        let conflicts = draft.rebase(onto: try stored())
        return (draft.makeProject(), conflicts)
    }

    func changesNothing(_ session: SessionRuntime) throws -> Bool {
        let update = try update(session)
        return try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(stored()))
    }

    /// An Update asks about the Tabs that another Mac added, and changes nothing besides.
    func asksOnlyAboutAddedTabs(_ session: SessionRuntime) throws -> Bool {
        let asks = try update(session).conflicts == [.layout] && session.baseIsRearranged
        session.baseIsRearranged = false
        defer { session.baseIsRearranged = true }
        return try asks && changesNothing(session)
    }

    func tearDown() {
        for store in launches {
            store.remoteTerminalRegistry.stop()
            for window in store.windows { window.tearDownAllPaneContent() }
        }
        first.tearDown()
    }
}

/// A relaunched Session of a running Project and its server (#1132): the app's store, layout and
/// registry on the real gateway and a real `BelfryServer` on 127.0.0.1.
@MainActor
struct RunRestoreTests {
    private typealias World = RunRestoreWorld
    private static let ended = "This Project isn't running on cameron any more. Choose File › Start Project Again."
    private static let startedAgain = "This Project was started again on cameron. Open it to see it."
    private static let quiet = ["terminals": 1, "device": 1]

    private func withWorld(permissions: DevicePermissions = .standard, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs, _ body: (World, EndToEndHarness) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, runs: true)
        do {
            let w = try World(harness, tabs: tabs)
            defer { w.tearDown() }
            try await body(w, harness)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }

    /// What nothing here may ever send.
    private func onlyAsks(_ w: World, since count: Int, allowing: Set<String> = [], _ location: SourceLocation = #_sourceLocation) {
        let kinds = Set(w.calls.kinds.dropFirst(count))
        #expect(kinds.isSubset(of: allowing.union(["terminals", "device", "info", "terminalStatuses", "runs", "run"])), "\(kinds)", sourceLocation: location)
    }

    private func end(_ harness: EndToEndHarness, _ ids: [String]? = nil) async {
        for terminal in await harness.provider.terminals() where terminal.state == .running && ids?.contains(terminal.id) != false {
            try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: harness.gateway.pin.hex))
        }
    }

    /// As ⌘T on another Mac, which joins the run.
    @discardableResult
    private func addElsewhere(_ mac: EndToEndHarness.OtherMac, to run: SessionRun, named name: String? = "Extra", slot: String = UUID().uuidString.lowercased()) async throws -> String {
        var labels = RunJoin.labels(run, slot: slot)
        labels[RemoteSentCreate.label] = "x"
        guard case .success(.created(let made, _)) = await mac.call(.create(mac.target, CreateTerminalRequest(workingDirectory: "/usr", labels: labels, description: name))) else {
            throw CancellationError()
        }
        return made.id
    }

    private func see(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: connection, metadata: nil))
    }

    // MARK: - The same run

    @Test func aRelaunchAttachesToTheSameRun() async throws {
        try await withWorld { w, harness in
            let first = try await w.open()
            let (run, ids) = (first.run, terminals(first))
            for _ in 0..<2 {
                let session = try #require(try w.relaunch())
                let count = w.calls.calls.count
                #expect(session.isRunCheckDue)
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
                #expect(session.run == run && terminals(session) == ids && !session.isRunCheckDue)
                #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == nil } && w.requests.count == 3)
                // The polls after it ask nothing more.
                for _ in 0..<3 { #expect(await w.asked { await w.answer() } == Self.quiet) }
                onlyAsks(w, since: count)
                #expect(try w.changesNothing(session))
            }
            #expect(harness.provider.typed == ProjectRunOpenWorld.typed && w.calls.starts.count == 1)
        }
    }

    /// Counted for each server: however many Sessions and Tabs, one question.
    @Test func twentyTabsOnThreeServersAskForRunsOnceEach() async throws {
        let pins = ["aa11", "bb22", "cc33"]
        let id = RunningProjectFixtures.projectID
        @Sendable nonisolated func list(_ pin: String) -> [TerminalInfo] {
            (0..<20).map { TerminalInfo(id: "\(pin)-\($0)", title: "zsh", createdAt: Date(timeIntervalSince1970: -3_600), columns: 80, rows: 24, creator: .device(name: "Mac", keyHash: "me"),
                                        labels: ["batty.project": id.uuidString.lowercased(), "belfry.run": "run-\(pin)", "belfry.slot": "\($0)"]) }
        }
        let w = try World(pin: pins[0]) { call in
            let pin = call.target?.pin ?? ""
            return switch call {
            case .terminals: .success(.terminals(list(pin)))
            case .device: .success(.device(DeviceInfo(deviceName: "Mac", keyHash: "me", permissions: ["controlOwn"])))
            case .runs: .success(.runs(RunList(runs: [RunSummary(id: "run-\(pin)", projectId: id.uuidString.lowercased(), name: "Batty", state: .running, members: RunMemberCounts(total: 20, running: 20), membersRevision: 1, arrangementRevision: 1)])))
            default: .failure(RunCallProxy.lost)
            }
        }
        defer { w.tearDown() }
        w.first.f.directory.replace(with: pins.map { GatewayPairedServer(pin: $0, name: $0, pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil) })
        for pin in pins {
            var project = w.first.f.project
            (project.id, project.name) = (id, "Site")
            project.rootPath = "/"
            project.hosts[pin] = ProjectHostUse()
            try w.store.projectStore.upsert(project)
            var run = RunningProjectFixtures.run((0..<20).map { RunningProjectFixtures.running("\($0)", terminal: "\(pin)-\($0)") })
            run.id = "run-\(pin)"
            run.projectId = id.uuidString.lowercased()
            guard case .opened = try w.store.attachSession(id: id, pin: pin, run: run, terminals: list(pin), folders: [w.first.f.localRoot.path: .missing],
                onServer: ProjectRemote(serverKeyHash: pin, serverName: pin, rootPath: "/")) else { throw CancellationError() }
        }
        try w.relaunch()
        let sessions = w.store.windows.flatMap(\.sessions).filter { $0.projectID == id }
        #expect(sessions.count == 3 && sessions.allSatisfy { terminals($0).count == 20 && $0.isRunCheckDue })
        #expect(await w.asked { await w.answer() } == ["terminals": 3, "device": 3, "runs": 3])
        #expect(await w.asked { await w.answer() } == ["terminals": 3, "device": 3])
        #expect(sessions.allSatisfy { terminals($0).count == 20 && $0.run != nil })
    }

    /// What to do comes last in the sentence, so a narrow Pane must not cut it.
    @Test func theEndOfAProjectIsReadableInANarrowPane() {
        let text = "Ended on cameron (exit 1). \(Self.ended)"
        func height(_ width: CGFloat, showsAll: Bool) -> CGFloat {
            NSHostingView(rootView: RemoteStatusStrip(text: text, paneID: UUID(), showsAll: showsAll).frame(width: width)).fittingSize.height
        }
        #expect(height(260, showsAll: false) == 22 && height(900, showsAll: false) == 22)
        #expect(height(900, showsAll: true) == 22)
        #expect(height(260, showsAll: true) > 34)
    }

    /// The Pane draws the sentence, in a window that is never shown.
    @Test func theTabsPaneSaysWhatBecameOfTheProject() async throws {
        let store = AppStateStore(), window = store.windows[0]
        let pane = try #require(window.sessions[0].focusedTerminalPane)
        let tab = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())))
        let snapshot = HeaderSnapshot(
            SessionDetailView(store: store, windowRuntime: window).environment(\.appStateStore, store), size: CGSize(width: 1100, height: 700))
        defer {
            for tab in pane.tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
            TerminalHostStore.shared.releaseHost(forWindowID: window.id)
            snapshot.probe.tearDown()
        }
        see(tab, .stopped(.gone))
        let text = try #require(tab.remote?.stripText)
        await snapshot.probe.settleConverged()
        #expect(snapshot.texts.contains { $0.characters == text.count && !$0.isTruncated }, "\(text.count) \(snapshot.texts)")
    }

    /// All that a launch with 20 Tabs on one server asks, until each Tab is live again, for
    /// terminals that run for an hour. None is on screen, so four listen at a time.
    @Test func twentyTabsAskAsLittleAsPlanned() async throws {
        let pin = "aa11", id = RunningProjectFixtures.projectID
        let list = (0..<20).map { TerminalInfo(id: "t-\($0)", title: "zsh", createdAt: Date(timeIntervalSince1970: -3_600), columns: 80, rows: 24, creator: .device(name: "Mac", keyHash: "me"),
                                               labels: ["batty.project": id.uuidString.lowercased(), "belfry.run": "run-1", "belfry.slot": "\($0)"]) }
        @Sendable nonisolated func answer(_ call: GatewayCall) -> Result<GatewayReply, GatewayCallError> {
            switch call {
            case .terminals: .success(.terminals(list))
            case .device: .success(.device(DeviceInfo(deviceName: "Mac", keyHash: "me", permissions: ["controlOwn"])))
            case .info: .success(.info(ServerInfo(name: "cameron", serverVersion: "1", keyHash: pin, capabilities: RemoteTerminalBridgeFixtures.offered)))
            case .runs: .success(.runs(RunList(runs: [RunSummary(id: "run-1", projectId: id.uuidString.lowercased(), name: "Batty", state: .running, members: RunMemberCounts(total: 20, running: 20), membersRevision: 1, arrangementRevision: 1)])))
            default: .failure(RunCallProxy.lost)
            }
        }
        let w = try World(pin: pin) { answer($0) }
        defer { w.tearDown() }
        var project = w.first.f.project
        (project.id, project.name) = (id, "Site")
        try w.store.projectStore.upsert(project)
        var run = RunningProjectFixtures.run((0..<20).map { RunningProjectFixtures.running("\($0)", terminal: "t-\($0)") })
        (run.id, run.projectId) = ("run-1", id.uuidString.lowercased())
        guard case .opened = try w.store.attachSession(id: id, pin: pin, run: run, terminals: list, folders: [w.first.f.localRoot.path: .missing], onServer: w.first.remote) else { throw CancellationError() }
        let data = try w.file()
        // As if each Tab had had control when Batty quit.
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"observer\"", with: "\"controller\"")
        let channel = FakeRemoteChannel()
        channel.reply(answer)
        let controls = RemoteControlRegistry(clock: TestClock())
        w.sharedChannel = (channel, controls)
        try w.relaunch(Data(text.utf8))
        let session = try #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == id })
        #expect(tabs(session).count == 20)
        for tab in tabs(session) { tab.remoteBridge?.start() }
        #expect(channel.calls.buffered.isEmpty)
        let registry = await w.asked { await w.answer() }
        #expect(registry == ["terminals": 1, "device": 1, "runs": 1])
        controls.listens.open(pins: [pin])
        for _ in 0..<20 {
            let open = try #require(await channel.opens.next())
            #expect(open.role == .controller && open.ifUncontrolled)
            open.replay("$ ")
        }
        let asked = Dictionary(channel.calls.buffered.map { ($0.kind, 1) }, uniquingKeysWith: +)
        #expect(asked["device"] == 1 && asked["info"] == 1 && Set(asked.keys) == ["device", "info", "terminals"], "\(asked)")
        #expect((5...20).contains(asked["terminals"] ?? 0), "\(asked)")
        // Nor do the polls after it ask more.
        #expect(await w.asked { await w.answer() } == Self.quiet)
    }

    /// One Project runs as before, another one ended.
    @Test func twoSessionsOfOneServerAskForRunsOnce() async throws {
        try await withWorld { w, _ in
            _ = try await w.open()
            var other = try w.stored()
            (other.id, other.name) = (UUID(), "Other")
            try w.store.projectStore.upsert(other)
            var run = RunningProjectFixtures.run([RunningProjectFixtures.running("a", terminal: "gone")])
            run.projectId = other.id.uuidString.lowercased()
            let info = TerminalInfo(id: "gone", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
            guard case .opened = try w.store.attachSession(id: other.id, pin: w.pin, run: run, terminals: [info], folders: [w.first.f.localRoot.path: .missing], onServer: w.first.remote) else { throw CancellationError() }
            let session = try #require(try w.relaunch())
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            let ended = try #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == other.id })
            #expect(tabs(ended).map { $0.remote?.projectEnd } == [.ended] && tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
        }
    }

    // MARK: - It ended meanwhile

    @Test func aRelaunchAfterTheProjectEndedStartsNothing() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open())
            await end(harness)
            let session = try #require(try w.relaunch())
            let (count, run) = (w.calls.calls.count, session.run)
            see(tabs(session)[0], .ended(exitCode: 0))
            #expect(tabs(session)[0].remote?.stripText == "Ended on cameron (exit 0)")
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            // One that says so already, one that finds out later, one that is gone.
            see(tabs(session)[1], .ended(exitCode: 1))
            see(tabs(session)[2], .stopped(.gone))
            #expect(tabs(session).map { $0.remote?.stripText } == [
                "Ended on cameron (exit 0). \(Self.ended)", "Ended on cameron (exit 1). \(Self.ended)", "This terminal no longer exists on cameron. \(Self.ended)",
            ])
            #expect(tabs(session)[2].remote?.statusLine == "This terminal no longer exists on cameron. \(Self.ended)")
            // Still that run's, so that a new Tab is refused, with the reason, and no terminal is left.
            #expect(session.run == run && terminals(session) == ids)
            #expect(w.store.newTabFollowingHome(in: try w.window) != nil)
            guard case .create(let folder, _, let labels, let tags, _)? = w.requests.last?.request else { throw CancellationError() }
            guard case .failure(let refusal) = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: folder, labels: labels, tags: tags))) else {
                Issue.record("expected a refusal")
                return
            }
            #expect(refusal.leavesOutcomeOpen == false)
            onlyAsks(w, since: count)
            #expect(harness.provider.typed == ProjectRunOpenWorld.typed && w.calls.starts.count == 1)
            #expect(await harness.provider.terminals().allSatisfy { $0.state != .running })
        }
    }

    /// The limit of a question runs on the test's clock also after a relaunch, so a busy Mac doesn't reach it.
    @Test(arguments: [false, true])
    func aQuestionAfterARelaunchHasNoRealLimit(limitPasses: Bool) async throws {
        try await withWorld { w, _ in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            let clock = try #require(w.store.projectRunClock as? PollClock).base
            // Its Tabs have stopped, so an attach asks the server.
            for tab in tabs(session) { see(tab, .stopped(.displaced)) }
            let gate = AsyncGate()
            w.hook.body = { call in
                guard case .run = call else { return nil }
                w.hook.body = nil
                // A question that is given up is cancelled.
                await withTaskCancellationHandler { await gate.enterAndWait() } onCancel: { gate.open() }
                return nil
            }
            var result: ProjectOpenOutcome?
            w.store.requestAttach(ProjectRunKey(projectID: w.id, pin: w.pin)) { result = $0 }
            try #require(await awaitBounded { await gate.waitUntilEntered() }, "the attach asks for the run")
            guard await clock.waitForSleepers(1) else {
                gate.open()
                Issue.record("the question has no limit on the test's clock")
                return
            }
            if limitPasses { await clock.advance(by: ProjectRunOpener.answerLimit) } else { gate.open() }
            await w.finish(\.projectAttachTask)
            if limitPasses {
                guard case .failure(ProjectOpenError.onServer(let problem))? = result else {
                    Issue.record("expected a problem, got \(String(describing: result))")
                    return
                }
                #expect(problem.message.hasPrefix("Can't reach cameron."))
            } else {
                #expect(try terminals(#require(result).get().session) == terminals(session))
            }
        }
    }

    /// What the sentence advises has to lead somewhere, also before a Tab knows that its terminal is gone.
    @Test func openingItAgainStartsItOnceAndTheOldTabsSaySo() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            await end(harness)
            let session = try #require(try w.relaunch())
            await w.answer()
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended && $0.remote?.connection == .connecting })
            var result: ProjectOpenOutcome?
            w.store.requestOpenProject(id: w.id, onServer: w.remote, completion: { result = $0 })
            await w.finish(\.projectOpenTask)
            let opened = try #require(result).get().session
            #expect(opened !== session && opened.run != session.run && w.calls.starts.count == 2)
            see(tabs(session)[0], .ended(exitCode: 0))
            #expect(tabs(session)[0].remote?.stripText == "Ended on cameron (exit 0). \(Self.startedAgain)")
            // As that says: it leads to the new Session, and starts nothing.
            w.store.requestOpenProject(id: w.id, onServer: w.remote, completion: { result = $0 })
            await w.finish(\.projectOpenTask)
            #expect(try #require(result).get().session === opened && w.calls.starts.count == 2)
        }
    }

    @Test func aDeletedProjectIsNotToBeOpenedAgain() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            await end(harness)
            let session = try #require(try w.relaunch())
            try w.store.projectStore.delete(id: w.id)
            await w.answer()
            see(tabs(session)[0], .ended(exitCode: 0))
            #expect(tabs(session)[0].remote?.stripText == "Ended on cameron (exit 0). This Project isn't running on cameron any more.")
            #expect(tabs(session)[0].remote?.stripShowsAll == true)
        }
    }

    @Test func aRelaunchAfterItWasStartedAgainSaysSo() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            let file = try w.file()
            await end(harness)
            // Another Mac starts it.
            let mac = try harness.otherMac()
            let project = try w.stored().opening(on: w.first.remote)
            let opener = ProjectRunOpener(projectID: w.id, server: RemoteServerRef(pin: w.pin, name: "cameron"), calls: RunCallProxy { await mac.call($0) }, clock: PollClock()) { _ in }
            #expect(await opener.look() == .notRunning(isLost: false))
            let outcome = await opener.start(try ProjectRunDefinition.make(project), of: project)
            guard case .running = outcome else {
                Issue.record("expected the other Mac's start, got \(outcome)")
                return
            }
            let session = try #require(try w.relaunch(file))
            let (count, ids) = (w.calls.calls.count, terminals(session))
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1])
            see(tabs(session)[0], .ended(exitCode: 0))
            #expect(tabs(session)[0].remote?.stripText == "Ended on cameron (exit 0). \(Self.startedAgain)")
            #expect(terminals(session) == ids && session.run?.runID != nil)
            onlyAsks(w, since: count)
            // Closing that Tab removes nothing from the other run.
            w.store.closeTab(id: tabs(session)[0].id)
            await w.finish(\.runPlaceTask)
            onlyAsks(w, since: count)
        }
    }

    /// The server lost its file of runs, and another Mac had it take the terminals into a new one.
    @Test func anotherRunWithTheseTerminalsIsTakenOver() async throws {
        try await withWorld(permissions: [.controlOwn, .controlOthers]) { w, harness in
            let ids = terminals(try await w.open())
            let session = try #require(try w.relaunch())
            var slots = ids.map { RunSlot(slot: "new-\($0)", terminal: $0, state: .running) }
            slots.append(RunSlot(slot: "new", terminal: "x", state: .running))
            var next = RunningProjectFixtures.run(slots)
            (next.id, next.projectId) = ("next", w.id.uuidString.lowercased())
            let summary = RunSummary(id: "next", projectId: next.projectId, name: "Batty", state: .running, members: RunMemberCounts(), membersRevision: 1, arrangementRevision: 1)
            w.hook.body = { [next] call in
                switch call {
                case .runs: .success(.runs(RunList(runs: [summary])))
                case .run: .success(.run(next))
                default: nil
                }
            }
            await w.answer()
            #expect(session.run == SessionRun(pin: w.pin, projectID: w.id, runID: "next"))
            #expect(terminals(session) == ids + ["x"] && tabs(session).map(\.runSlot) == slots.map(\.slot))
            // The next file says so too.
            w.hook.body = nil
            #expect(try w.relaunch()?.run?.runID == "next")
        }
    }

    @Test func theServerLostTheRunButTheTerminalsRun() async throws {
        for isOldServer in [false, true] {
            try await withWorld { w, _ in
                let ids = terminals(try await w.open())
                let session = try #require(try w.relaunch())
                w.hook.body = { call in
                    guard case .runs = call else { return nil }
                    return isOldServer ? .failure(.belfry(.http(status: 404, message: ""))) : .success(.runs(RunList(runs: [])))
                }
                let asked = await w.asked { await w.answer() }
                #expect(asked == (isOldServer ? ["terminals": 1, "device": 1, "runs": 1] : ["terminals": 2, "device": 1, "runs": 1]))
                #expect(session.run == nil && session.showsWhatRuns && session.runPlace != nil && terminals(session) == ids)
                #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
                // A new Tab then belongs to no run.
                _ = w.store.newTabFollowingHome(in: try w.window)
                guard case .create(_, _, let labels, _, _)? = w.requests.last?.request else { throw CancellationError() }
                #expect(labels == ["batty.project": w.id.uuidString.lowercased()])
            }
        }
    }

    /// It ends between the list and the answer about the runs.
    @Test func aProjectThatEndsWhileItIsAskedAboutIsOver() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            w.hook.body = { call in
                if case .runs = call { for terminal in await harness.provider.terminals() { try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: "")) } }
                return nil
            }
            #expect(await w.asked { await w.answer() } == ["terminals": 2, "device": 1, "runs": 1])
            #expect(session.run != nil && tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
        }
    }

    @Test func aProjectThatIsBeingEndedIsLookedAtAgain() async throws {
        try await withWorld { w, _ in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            let summary = RunSummary(id: session.run?.runID ?? "", projectId: w.id.uuidString.lowercased(), name: "Batty", state: .ending, members: RunMemberCounts(), membersRevision: 1, arrangementRevision: 1)
            w.hook.body = { call in if case .runs = call { .success(.runs(RunList(runs: [summary]))) } else { nil } }
            await w.answer()
            #expect(session.isRunCheckDue && session.run != nil && tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
            w.hook.body = nil
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(!session.isRunCheckDue)
        }
    }

    /// Another Mac ended it, or also started it again, and its programs take their time. The Session
    /// keeps its run, so it can say what became of it.
    @Test(arguments: [false, true]) func aRelaunchWhileItsTerminalsAreEndingForgetsNoRun(startedAgain: Bool) async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open()), session = try #require(try w.relaunch()), run = try #require(session.run)
            let project = try w.stored().opening(on: w.first.remote), id = w.id.uuidString.lowercased()
            harness.provider.delayExits(of: Set(ids))
            _ = await harness.call(.runEnd(harness.target, projectID: id, membersRevision: 1, run: run.runID))
            if startedAgain {
                let definition = try ProjectRunDefinition.make(project)
                let start = RunStartRequest(definition: definition.definition, commandsHash: definition.commandsHash)
                guard case .success(.runStarted(let started)) = await harness.call(.runStart(harness.target, projectID: id, start)), started.started else {
                    Issue.record("expected a start beside them")
                    return
                }
            }
            for _ in 0..<2 {
                await w.answer()
                #expect(session.run == run && session.isRunCheckDue && terminals(session) == ids && tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
            }
            harness.provider.finishExits()
            await w.answer()
            #expect(session.run == run && !session.isRunCheckDue && terminals(session) == ids)
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd?.isRunningAgain == startedAgain })
            #expect(await w.asked { await w.answer() } == Self.quiet)
        }
    }

    // MARK: - No answer

    @Test func aRelaunchWithTheServerAwayKeepsTheSession() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open())
            let file = try w.file()
            await end(harness)
            for error in [RunCallProxy.lost, .signInRequired(GatewaySignInNeeded(account: RemoteTerminalErrorFixtures.account, serverName: "cameron", recent: false, appUnavailable: false)), .notPaired(pin: w.pin)] {
                var session = try #require(try w.relaunch(file))
                w.hook.body = { _ in .failure(error) }
                for _ in 0..<2 {
                    let count = w.calls.calls.count
                    await w.answer()
                    // Nothing but the list and what goes with it, and no sign-in page.
                    #expect(Set(w.calls.kinds.dropFirst(count)).isSubset(of: ["terminals", "device", "info"]))
                    #expect(session.isRunCheckDue && session.run != nil && terminals(session) == ids && w.store.remoteSignInTask == nil)
                    see(tabs(session)[0], .unreachable)
                    #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
                    #expect(tabs(session)[0].remote?.stripText?.contains("Project") == false)
                    #expect(try w.file() == file)
                    session = try #require(try w.relaunch())
                }
                // It answers.
                w.hook.body = nil
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
                #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
            }
        }
    }

    /// The list came, and the question about the runs got no answer.
    @Test func aLostAnswerAboutTheRunsWaitsForTheNextOne() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            await end(harness)
            let session = try #require(try w.relaunch())
            for error in [RunCallProxy.lost, .helperTooOld, .belfry(.http(status: 500, message: "")), .belfry(.invalidResponse)] {
                w.hook.body = { call in if case .runs = call { .failure(error) } else { nil } }
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
                #expect(session.isRunCheckDue && session.run != nil && tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
            }
            w.hook.body = nil
            await w.answer()
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
        }
    }

    /// The server is asked and says nothing until the limit has passed.
    @Test func aQuestionWithoutAnAnswerIsAskedAgainWithTheNextList() async throws {
        try await withWorld { w, _ in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            let late = AsyncGate()
            defer { late.open() }
            w.hook.body = { call in
                guard case .runs = call else { return nil }
                await late.enterAndWait()
                return .failure(RunCallProxy.lost)
            }
            let asked = Task { await w.asked { await w.answer() } }
            await late.waitUntilEntered()
            #expect(await w.limits.waitForSleepers(1), "the question has no limit on this clock")
            #expect(await w.limits.advance(by: ProjectRunOpener.answerLimit) == 1)
            #expect(await awaitTaskValueBounded(asked) == ["terminals": 1, "device": 1, "runs": 1])
            #expect(session.isRunCheckDue && session.run != nil)
            w.hook.body = nil
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(!session.isRunCheckDue && tabs(session).allSatisfy { $0.remote?.projectEnd == nil })
            #expect(await w.asked { await w.answer() } == Self.quiet)
        }
    }

    /// Lists can come every few seconds.
    @Test func anUnansweredRunCheckIsAskedOnceAMinute() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            await end(harness)
            let session = try #require(try w.relaunch())
            let (store, clock) = (w.store, TestClock())
            store.remoteTerminalRegistry.stop()
            store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: clock, wakeCenter: NotificationCenter(), uptime: { clock.now.timeIntervalSince1970 })
            w.hook.body = { call in if case .runs = call { .failure(RunCallProxy.lost) } else { nil } }
            await w.answer()
            #expect(session.isRunCheckDue)
            let list = try #require(store.remoteTerminalRegistry.snapshots[w.pin]).terminals
            /// The calls that five lists cause.
            @MainActor func fiveLists() async -> [String: Int] {
                let before = w.calls.calls.count
                for _ in 0..<5 {
                    store.remoteTerminalRegistry.take(list, pin: w.pin)
                    await w.finish(store.runningProjects.question(w.pin).map { question in Task { _ = await question.value } })
                    for task in store.runCheckTasks.values { await w.finish(task) }
                }
                return Dictionary(w.calls.kinds.dropFirst(before).map { ($0, 1) }, uniquingKeysWith: +)
            }
            #expect(await fiveLists() == [:])
            clock.setWallClock(clock.now.addingTimeInterval(60))
            #expect(await fiveLists() == ["runs": 1])
            w.hook.body = nil
        }
    }

    @Test func aServerThatReturnsIsCheckedOnce() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            await w.answer()
            w.hook.body = { _ in .failure(RunCallProxy.lost) }
            await w.answer()
            await w.answer()
            #expect(session.isRunCheckDue)
            w.hook.body = nil
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(await w.asked { await w.answer() } == Self.quiet)
            // After this Mac woke, once.
            await end(harness)
            w.store.remoteTerminalRegistry.noteWake()
            await w.finish(w.store.remoteTerminalRegistry.eventTask)
            for task in w.store.runCheckTasks.values { await w.finish(task) }
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
            #expect(await w.asked { await w.answer() } == Self.quiet)
        }
    }

    /// A question was on its way when this Mac fell asleep. Its answer is of that time.
    @Test func aCheckAfterAWakeUsesNoAnswerFromBefore() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            let session = try #require(try w.relaunch())
            await w.answer()
            let old = await harness.call(.runs(harness.target))
            let gate = AsyncGate()
            w.hook.body = { call in
                guard case .runs = call else { return nil }
                w.hook.body = nil
                await gate.enterAndWait()
                return old
            }
            let question = w.store.runningProjects.ask(w.pin)
            await gate.waitUntilEntered()
            await end(harness)
            w.store.remoteTerminalRegistry.noteWake()
            await w.finish(w.store.remoteTerminalRegistry.eventTask)
            for task in w.store.runCheckTasks.values { await w.finish(task) }
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
            gate.open()
            _ = await question.value
            #expect(w.store.runningProjects.server(w.pin)?.rows.isEmpty == true, "the old answer isn't kept")
        }
    }

    @Test func anUnpairedServerIsNotAsked() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open())
            let server = try #require(w.first.f.directory.servers.first)
            await end(harness)
            let session = try #require(try w.relaunch())
            w.store.startRemoteTerminalRegistry()
            let paired = GatewayPairedServer(pin: server.pin, name: "cameron", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "cameron")
            let other = GatewayPairedServer(pin: "bb22", name: "joe", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)
            await w.finish(w.store.remoteTerminalRegistry.launchTask)
            for task in w.store.runCheckTasks.values { await w.finish(task) }
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended })
            w.first.f.directory.replace(with: [other])
            await w.finish(w.store.remoteTerminalRegistry.launchTask)
            let count = w.calls.calls.count
            await w.answer()
            #expect(w.calls.calls.dropFirst(count).allSatisfy { $0.target?.pin == "bb22" })
            #expect(terminals(session) == ids && session.run != nil && session.isRunCheckDue)
            // Paired again.
            w.first.f.directory.replace(with: [paired])
            await w.finish(w.store.remoteTerminalRegistry.launchTask)
            for task in w.store.runCheckTasks.values { await w.finish(task) }
            #expect(!session.isRunCheckDue && w.calls.kinds.dropFirst(count).contains("runs"))
        }
    }

    // MARK: - Tabs added elsewhere

    @Test func aTerminalAddedElsewhereGetsATab() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let (run, ids) = (try #require(opened.run), terminals(opened))
            let mac = try harness.otherMac()
            var session = try #require(try w.relaunch())
            let id = try await addElsewhere(mac, to: run)
            let dead = try await addElsewhere(mac, to: run, named: "Dead")
            await end(harness, [dead])
            let (count, focus) = (w.calls.calls.count, session.tree.allPanes[0].activeTabID)
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1])
            #expect(terminals(session) == ids + [id] && session.tree.allPanes[0].activeTabID == focus)
            let tab = try #require(tabs(session).last)
            #expect(tab.titleOverride == "Extra" && tab.runSlot != nil && tab.isAddedToRun && tab.startupCommandRecord == .unsure && tab.projectStartupCommand == nil)
            // It only watches: control is the user's to take.
            #expect(w.requests.last?.request == .runMember(terminalID: id) && tab.remoteBridge?.snapshot.role == .observer)
            #expect(tab.remoteBridge?.persistedRecord?.role == .observer)
            onlyAsks(w, since: count)
            #expect(await w.asked { await w.answer() } == Self.quiet)
            // Once: also over quick relaunches, whether or not the check was done.
            for isAnswered in [true, false, false, true] {
                session = try #require(try w.relaunch())
                if isAnswered { await w.answer() }
                #expect(terminals(session) == ids + [id])
            }
            // Closed, it stays closed.
            await w.close(try #require(tabs(session).last))
            session = try #require(try w.relaunch())
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(terminals(session) == ids)
            #expect(harness.provider.typed == ProjectRunOpenWorld.typed && w.calls.starts.count == 1)
        }
    }

    @Test func aQuitBeforeTheAnswerAddsNoTabTwice() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let (run, ids) = (try #require(opened.run), terminals(opened))
            let id = try await addElsewhere(try harness.otherMac(), to: run)
            let old = try #require(try w.relaunch())
            let store = w.store
            // The next launch begins while the first one waits for its answer.
            w.hook.body = { [unowned w] call in
                guard case .run = call else { return nil }
                w.hook.body = nil
                _ = try? w.relaunch()
                return nil
            }
            await store.remoteTerminalRegistry.refresh(pins: [w.pin])
            for task in store.runCheckTasks.values { await w.finish(task) }
            let session = try w.session
            #expect(session !== old && terminals(session) == ids)
            await w.answer()
            #expect(terminals(session) == ids + [id])
        }
    }

    /// In a visible terminal Pane, with a view and a hidden Pane before it, in an unselected Session.
    @Test func anAddedTabMovesNoFocus() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let window = try w.window
            let hidden = opened.tree.allPanes[0]
            let run = try #require(opened.run)
            // Two Panes; the first is hidden and the second one, a local Tab's, has the focus.
            let visible = try #require(opened.tree.splitPane(id: hidden.id, direction: .horizontal, tabs: [TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)], isSessionSelected: true))
            window.hidePane(id: hidden.id)
            let plain = window.addSession(title: "Plain")
            window.selectedSessionID = plain.id
            let session = try #require(try w.relaunch())
            let now = try w.window
            let before = (now.selectedSessionID, session.tree.focusedPaneID, session.tree.allPanes.map(\.activeTabID), session.tree.allPanes.map(\.isHidden), w.store.windows.count)
            #expect(before.0 == plain.id)
            let id = try await addElsewhere(try harness.otherMac(), to: run)
            await w.answer()
            #expect(session.tree.allPanes.first { $0.id == visible.id }?.tabs.last?.remote?.terminalID == id)
            #expect(now.selectedSessionID == before.0 && session.tree.focusedPaneID == before.1 && session.tree.allPanes.map(\.activeTabID) == before.2)
            #expect(session.tree.allPanes.map(\.isHidden) == before.3 && w.store.windows.count == before.4)
        }
    }

    @Test func anUnknownClosedListAddsNothing() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let (run, ids) = (try #require(opened.run), terminals(opened))
            try await addElsewhere(try harness.otherMac(), to: run)
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased()])
            var snapshot = try #require(HostLayoutSnapshot.decode(try w.file()))
            snapshot.projectRuns?[opened.id.uuidString]?.closed = nil
            var session = try #require(try w.relaunch(try snapshot.encoded()))
            for _ in 0..<2 {
                #expect(session.runClosed == nil)
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
                #expect(terminals(session) == ids && session.runClosed == nil)
                session = try #require(try w.relaunch())
            }
        }
    }

    // MARK: - What the user does meanwhile

    @Test func aTabClosedWithCommandWStaysClosed() async throws {
        try await withWorld { w, _ in
            let opened = try await w.open()
            let ids = terminals(opened)
            await w.close(tabs(opened)[1])
            for _ in 0..<2 {
                let session = try #require(try w.relaunch())
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
                #expect(terminals(session) == [ids[0], ids[2]])
            }
            // Opened as a new Session it is back.
            w.store.removeSession(id: try w.session.id)
            var result: ProjectOpenOutcome?
            w.store.requestOpenProject(id: w.id, onServer: w.remote, completion: { result = $0 })
            await w.finish(\.projectOpenTask)
            #expect(terminals(try #require(result).get().session) == ids)
        }
    }

    enum Act: CaseIterable { case closesTheNewOne, closesAnother, closesSession, commandT, savesAsProject, reconnects }

    /// While the server is asked for the run that has the new terminal.
    @Test(arguments: Act.allCases)
    func whatTheUserDoesWhileTheServerIsAskedCounts(_ act: Act) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let (run, ids) = (try #require(opened.run), terminals(opened))
            let mac = try harness.otherMac()
            let id = try await addElsewhere(mac, to: run)
            let session = try #require(try w.relaunch())
            let reopen = { (w: World) in
                w.store.reattachRemoteTerminal(on: RemoteServerRef(pin: w.pin, name: "cameron"), terminalID: id, labels: nil, request: .restore(terminalID: id, savedRole: .observer), in: nil)
            }
            var newTab: TabRuntime?
            w.hook.body = { [unowned w] call in
                guard case .run = call else { return nil }
                w.hook.body = nil
                switch act {
                // Opened from Remote Terminals and closed again.
                case .closesTheNewOne: if let tab = reopen(w) { w.store.closeTab(id: tab.id) }
                case .reconnects: newTab = reopen(w)
                case .closesAnother: w.store.closeTab(id: self.tabs(session)[0].id)
                case .closesSession: w.store.removeSession(id: session.id)
                case .commandT:
                    newTab = (try? w.window).flatMap { w.store.newTabFollowingHome(in: $0) }
                    // The server made its terminal, and the Tab hasn't heard yet.
                    if case .create(let folder, _, let labels, _, _)? = w.requests.last?.request {
                        _ = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: folder, labels: labels)))
                    }
                case .savesAsProject:
                    session.forgetRun()
                    session.projectID = UUID()
                }
                return nil
            }
            await w.answer()
            switch act {
            case .closesTheNewOne: #expect(terminals(session) == ids && session.runClosed == [id])
            case .reconnects: #expect(terminals(session) == ids + [id] && tabs(session).last === newTab)
            case .closesAnother: #expect(terminals(session) == Array(ids.dropFirst()) + [id])
            case .closesSession: #expect(!w.store.remoteTabs().contains { $0.remote?.terminalID == id })
            case .commandT:
                #expect(terminals(session) == ids + [id] && tabs(session).count == 5 && tabs(session).contains { $0 === newTab })
                #expect(await harness.provider.terminals().count == 5)
            case .savesAsProject: #expect(terminals(session) == ids && session.run == nil)
            }
        }
    }

    /// A ⌘T Tab that closed before its terminal's id was known.
    @Test func aTabClosedBeforeItsTerminalIsKnownStaysClosed() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            var session = try #require(try w.relaunch())
            await w.answer()
            let ids = terminals(session)
            let tab = try #require(w.store.newTabFollowingHome(in: try w.window))
            guard case .create(let folder, _, let labels, _, _)? = w.requests.last?.request else { throw CancellationError() }
            await w.close(tab)
            guard case .success = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: folder, labels: labels))) else { throw CancellationError() }
            session = try #require(try w.relaunch())
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(terminals(session) == ids)
        }
    }

    /// The Project's terminal was open in another Session, and closed there.
    @Test func aTabClosedInAnotherSessionStaysClosed() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let run = try #require(opened.run)
            let id = try await addElsewhere(try harness.otherMac(), to: run)
            let session = try #require(try w.relaunch())
            let ids = terminals(session)
            let plain = try w.window.addSession(title: "Plain")
            plain.tree.allPanes[0].addTab(workingDirectory: "/tmp")
            // Shown there while the check is made, so it isn't new.
            let tab = try #require(w.store.openRemoteTerminal(on: RemoteServerRef(pin: w.pin, name: "cameron"), .attach(terminalID: id, role: .observer), inPaneID: plain.tree.allPanes[0].id))
            await w.answer()
            #expect(terminals(session) == ids)
            await w.close(tab)
            w.store.expectRunChecks()
            await w.answer()
            #expect(terminals(session) == ids && session.runClosed == [id])
        }
    }

    /// An open and a check at once: one Session, one Tab for each terminal.
    @Test func openingTheProjectDuringTheCheckShowsEachTerminalOnce() async throws {
        for opensFirst in [true, false] {
            try await withWorld { w, harness in
                let opened = try await w.open()
                let (run, ids) = (try #require(opened.run), terminals(opened))
                let id = try await addElsewhere(try harness.otherMac(), to: run)
                let session = try #require(try w.relaunch())
                // Its Tabs have stopped, so an open asks the server and makes a Session.
                for tab in tabs(session) { see(tab, .stopped(.displaced)) }
                var result: ProjectOpenOutcome?
                w.hook.body = { [unowned w] call in
                    guard case .run = call else { return nil }
                    w.hook.body = nil
                    if opensFirst {
                        w.store.requestOpenProject(id: w.id, onServer: w.remote, completion: { result = $0 })
                        await w.finish(\.projectOpenTask)
                    } else {
                        await w.store.remoteTerminalRegistry.refresh(pins: [w.pin])
                    }
                    return nil
                }
                if opensFirst {
                    await w.answer()
                } else {
                    w.store.requestOpenProject(id: w.id, onServer: w.remote, completion: { result = $0 })
                    await w.finish(\.projectOpenTask)
                    for task in w.store.runCheckTasks.values { await w.finish(task) }
                }
                _ = try #require(result).get()
                let shown = w.store.remoteTabs().compactMap { $0.remote?.terminalID }
                #expect(shown.count(where: { $0 == id }) == 1)
                #expect(Set(shown) == Set(ids + [id]))
                #expect(w.calls.starts.count == 1 && harness.provider.typed == ProjectRunOpenWorld.typed)
            }
        }
    }

    // MARK: - An older Batty's terminals

    @Test func anOlderBattysTerminalJoins() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open())
            let project = ["batty.project": w.id.uuidString.lowercased(), "batty.slot": "0.1"]
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: project)
            harness.provider.add("others", creator: .device(name: "Other", keyHash: String(repeating: "f", count: 64)), replay: Data(), outputOffset: 0, labels: project)
            harness.provider.add("program", creator: .local(client: "belfry"), replay: Data(), outputOffset: 0, labels: project)
            let session = try #require(try w.relaunch())
            let count = w.calls.calls.count
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1, "runAddMembers": 1])
            #expect(terminals(session) == ids + ["old"])
            onlyAsks(w, since: count, allowing: ["runAddMembers"])
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
            #expect(run.slots.compactMap(\.terminal) == ids + ["old"] && tabs(session).map(\.runSlot) == run.slots.map(\.slot))
            #expect(await w.asked { await w.answer() } == Self.quiet)
            #expect(try w.asksOnlyAboutAddedTabs(session))
        }
    }

    /// The server refuses it: it isn't asked again and again, and gets no Tab.
    @Test func aRefusedOneIsLeftAlone() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open())
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased()])
            let session = try #require(try w.relaunch())
            w.hook.body = { call in if case .runAddMembers = call { .failure(.runRefused(RunRefusal(error: "", code: BelfryErrorCode.notPermitted))) } else { nil } }
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1, "runAddMembers": 1])
            #expect(terminals(session) == ids && session.run != nil)
            #expect(await w.asked { await w.answer() } == Self.quiet)
        }
    }

    /// The older terminal is being ended (Belfry 0.4.3 or later). The next one joins all the same.
    @Test func oneThatIsBeingEndedIsLeftOutAndTheNextOneJoins() async throws {
        try await withWorld { w, harness in
            let ids = terminals(try await w.open()), labels = ["batty.project": w.id.uuidString.lowercased()]
            harness.provider.add("going", creator: harness.creator, replay: Data(), outputOffset: 0, createdAt: Date(timeIntervalSince1970: 1), labels: labels)
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: labels)
            harness.provider.delayExits(of: ["going"])
            let session = try #require(try w.relaunch())
            _ = await harness.call(.terminate(harness.target, id: "going"))
            #expect(await harness.provider.terminals().contains { $0.id == "going" && $0.state == .running })
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1, "runAddMembers": 2])
            #expect(terminals(session) == ids + ["old"] && session.run != nil && !session.isRunCheckDue)
            #expect(await w.asked { await w.answer() } == Self.quiet)
        }
    }

    /// The Project ends, or nobody answers, while an older terminal is to join.
    @Test func anUnclearJoinIsLookedAtAgain() async throws {
        let ended = GatewayCallError.runRefused(RunRefusal(error: "", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.notRunning))
        for error in [ended, RunCallProxy.lost] {
            try await withWorld { w, harness in
                let ids = terminals(try await w.open())
                harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased()])
                let session = try #require(try w.relaunch())
                w.hook.body = { call in if case .runAddMembers = call { .failure(error) } else { nil } }
                await w.answer()
                #expect(session.isRunCheckDue && terminals(session) == ids)
                w.hook.body = nil
                await end(harness)
                await w.answer()
                #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == .ended } && terminals(session) == ids && !session.isRunCheckDue)
            }
        }
    }

    /// Nothing more joins for a Session that is gone.
    @Test func closingTheSessionStopsTheJoins() async throws {
        try await withWorld { w, harness in
            _ = try await w.open()
            for id in ["old1", "old2"] {
                harness.provider.add(id, creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased()])
            }
            let session = try #require(try w.relaunch())
            w.hook.body = { [unowned w] call in
                if case .runAddMembers = call { w.store.removeSession(id: session.id) }
                return nil
            }
            #expect(await w.asked { await w.answer() }["runAddMembers"] == 1)
        }
    }

    /// One whose create asked for the run: the server adds it, and nobody else.
    @Test func aTerminalThatJoinsByItselfGetsOnePlace() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let (run, ids) = (try #require(opened.run), terminals(opened))
            // Made, and not in the run yet.
            harness.provider.add("coming", creator: harness.creator, replay: Data(), outputOffset: 0, labels: RunJoin.labels(run, slot: "own"))
            let session = try #require(try w.relaunch())
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1])
            #expect(terminals(session) == ids)
        }
    }

    @Test func aSessionWithoutASavedRunGetsItByTerminalID() async throws {
        for hasMarks in [true, false] {
            try await withWorld { w, harness in
                let opened = try await w.open()
                let (run, ids) = (try #require(opened.run), terminals(opened))
                try await addElsewhere(try harness.otherMac(), to: run)
                var root = try #require(JSONSerialization.jsonObject(with: try w.file()) as? [String: Any])
                root["projectRuns"] = nil
                var text = String(decoding: try JSONSerialization.data(withJSONObject: root, options: .sortedKeys), as: UTF8.self)
                if !hasMarks { text = text.replacing(#/"runMember":\{[^}]*\},?/#, with: "") }
                let session = try #require(try w.relaunch(Data(text.utf8)))
                #expect(session.run == nil && session.showsWhatRuns == hasMarks)
                #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1, "run": 1])
                #expect(session.run == run && session.runPlace == SessionRunPlace(pin: w.pin, folder: "/") && session.showsWhatRuns)
                // Nobody knows what was closed, so nothing is added, now or later.
                #expect(terminals(session) == ids && session.runClosed == nil && tabs(session).allSatisfy { $0.runSlot != nil })
                #expect(try w.changesNothing(session))
                let again = try #require(try w.relaunch())
                await w.answer()
                #expect(again.run == run && again.runClosed == nil && terminals(again) == ids)
            }
        }
    }

    @Test func nothingIsAdoptedAtLaunch() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let ids = terminals(opened)
            // As an older Batty leaves them: no run at all.
            for id in ids { try await harness.provider.annotate(id, .labels(["batty.project": w.id.uuidString.lowercased()])) }
            opened.forgetRun()
            for tab in tabs(opened) { tab.runSlot = nil }
            let session = try #require(try w.relaunch())
            #expect(await w.asked { await w.answer() } == Self.quiet)
            #expect(session.run == nil && terminals(session) == ids && !session.isRunCheckDue)
        }
    }

    /// Held while Remote Terminals was off, the Session's Tabs aren't there to compare with.
    @Test func aSessionWhoseTabsAreHeldIsLeftAlone() async throws {
        try await withWorld { w, _ in
            let opened = try await w.open()
            opened.tree.allPanes[0].addTab(workingDirectory: "/tmp")
            let session = try #require(try w.relaunch(remoteTerminals: false))
            w.first.f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            // The list names its run, so Batty learns that the Project runs; the Session isn't checked.
            #expect(await w.asked { await w.answer() } == ["terminals": 1, "device": 1, "runs": 1])
            #expect(await w.asked { await w.answer() } == Self.quiet)
            #expect(tabs(session).count == 1 && w.store.runCheckTasks.isEmpty)
            let next = try #require(try w.relaunch())
            await w.answer()
            #expect(terminals(next).count == 3)
        }
    }

    // MARK: - Update Project

    @Test func anAddedTabIsNoChangeOfTheUsersOwn() async throws {
        // Named, and with nothing that tells its Tabs apart.
        for saved in [ProjectRunOpenWorld.tabs, [ProjectTab(), ProjectTab()]] {
            try await withWorld(tabs: saved) { w, harness in
                let opened = try #require(await w.first.open(answer: .run(rememberApproval: true)) ?? nil).get().session
                let run = try #require(opened.run)
                let mac = try harness.otherMac()
                try await addElsewhere(mac, to: run)
                let session = try #require(try w.relaunch())
                try await addElsewhere(mac, to: run, named: nil)
                await w.answer()
                #expect(tabs(session).count == saved.count + 2)
                #expect(try w.asksOnlyAboutAddedTabs(session))
                // Nor after the next launch, or once a Tab reports its folder.
                let again = try #require(try w.relaunch())
                await w.answer()
                #expect(try w.asksOnlyAboutAddedTabs(again))
                // Without that question a change of the user's own is saved, and only that.
                again.baseIsRearranged = false
                tabs(again)[0].titleOverride = "renamed"
                let update = try w.update(again)
                if update.conflicts.isEmpty { #expect(update.project.layout.panes[0].tabs.first?.title == "renamed") }
                #expect(update.project.startupCommands.map(\.command) == saved.compactMap(\.startupCommand))
            }
        }
    }

    enum Change: CaseIterable { case rename, close, reorder, addLocal, split }

    @Test(arguments: Change.allCases, [true, false])
    func anUpdateWithOwnChangesAndAnAddedTabLosesNothing(_ change: Change, isBefore: Bool) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let run = try #require(opened.run)
            try await addElsewhere(try harness.otherMac(), to: run)
            var session = opened
            @MainActor func act() {
                let pane = session.tree.allPanes[0]
                switch change {
                case .rename: pane.tabs[1].titleOverride = "renamed"
                case .close: w.store.closeTab(id: pane.tabs[1].id)
                case .reorder: pane.tabs.swapAt(0, 1)
                case .addLocal: pane.addTab(workingDirectory: "/tmp")
                case .split: _ = session.tree.splitPane(id: pane.id, direction: .vertical, tabs: [TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)], isSessionSelected: false)
                }
            }
            if isBefore { act() }
            session = try #require(try w.relaunch())
            await w.answer()
            #expect(tabs(session).contains { $0.titleOverride == "Extra" })
            if !isBefore { act() }
            // Else each of these is a question.
            session.baseIsRearranged = false
            let update = try w.update(session)
            let saved = update.project.layout.panes.flatMap(\.tabs)
            // What is asked about isn't saved unasked.
            guard update.conflicts.isEmpty else { return }
            let kept = Dictionary(saved.map { ($0.title ?? "", $0.startupCommand) }, uniquingKeysWith: { first, _ in first })
            #expect(kept["Server"] == "make serve" && kept["Shell"] == .some(nil))
            switch change {
            case .rename: #expect(kept["renamed"] == "swift test")
            case .close: #expect(kept["Tests"] == nil)
            case .reorder, .addLocal, .split: #expect(kept["Tests"] == "swift test")
            }
            if let extra = kept["Extra"] { #expect(extra == nil) }
        }
    }

    enum Edit: CaseIterable { case rename, command, removesTab, addsTab, reorders }

    /// Another Mac edits the saved Project, and adds a Tab to the running one.
    @Test(arguments: Edit.allCases, [true, false])
    func anUpdateKeepsWhatAnotherMacSavedBesideAnAddedTab(_ edit: Edit, isEditFirst: Bool) async throws {
        try await withWorld { w, harness in
            let run = try #require(try await w.open().run)
            @MainActor func change() throws {
                var project = try w.stored()
                var pane = project.layout.panes[0]
                switch edit {
                case .rename: pane.tabs[1].title = "Checks"
                case .command: pane.tabs[1].startupCommand = "swift test --quick"
                case .removesTab: pane.tabs.remove(at: 1)
                case .addsTab: pane.tabs.append(ProjectTab(title: "Logs", startupCommand: "tail -f log"))
                case .reorders: pane.tabs.swapAt(0, 1)
                }
                project.layout.root = .pane(pane)
                try w.store.projectStore.upsert(project)
            }
            if isEditFirst { try change() }
            try await addElsewhere(try harness.otherMac(), to: run)
            _ = try w.relaunch()
            await w.answer()
            if !isEditFirst { try change() }
            for _ in 0..<2 {
                let session = try w.session
                #expect(tabs(session).count == 4)
                #expect(try w.asksOnlyAboutAddedTabs(session))
                // Without that question, a change of the user's own is kept beside it, or asked about.
                session.baseIsRearranged = false
                let name = tabs(session)[2].titleOverride
                tabs(session)[2].titleOverride = "mine"
                let update = try w.update(session)
                if update.conflicts.isEmpty {
                    #expect(update.project.startupCommands.map(\.command) == (try w.stored()).startupCommands.map(\.command))
                    #expect(!update.project.layout.panes[0].tabs.contains { $0.title == "Extra" })
                }
                tabs(session)[2].titleOverride = name
                session.baseIsRearranged = true
                _ = try w.relaunch()
                await w.answer()
            }
        }
    }

    // MARK: - The flag

    @Test func theCheckSendsNoStartEndOrRemove() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let run = try #require(opened.run)
            let mac = try harness.otherMac()
            try await addElsewhere(mac, to: run)
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased()])
            let count = w.calls.calls.count
            for step in 0..<4 {
                try w.relaunch()
                await w.answer()
                if step == 1 { await end(harness, [terminals(opened)[0]]) }
                if step == 2 { await end(harness) }
            }
            onlyAsks(w, since: count, allowing: ["runAddMembers"])
            guard case .success(.run(let status)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
            #expect(status.id == run.runID && status.state == .ended && status.slots.count == 5)
        }
    }

    /// The same file, with and without the flag: no call but the list's.
    @Test func withTheFlagOffNoRunIsAskedForAtLaunch() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            try await addElsewhere(try harness.otherMac(), to: try #require(opened.run))
            let file = try w.file()
            let session = try #require(try w.relaunch(file, projectRuns: false))
            let ids = terminals(session)
            let count = w.calls.calls.count
            w.store.startRemoteTerminalRegistry()
            await w.finish(w.store.remoteTerminalRegistry.launchTask)
            #expect(Set(w.calls.kinds.dropFirst(count)) == ["terminals", "device"] && w.calls.calls.count == count + 2)
            // Away, back, awake again, and with a Tab closed.
            w.hook.body = { _ in .failure(RunCallProxy.lost) }
            await w.answer()
            w.hook.body = nil
            for _ in 0..<2 { #expect(await w.asked { await w.answer() } == Self.quiet) }
            w.store.remoteTerminalRegistry.noteWake()
            await w.finish(w.store.remoteTerminalRegistry.eventTask)
            #expect(w.store.runCheckTasks.isEmpty && !session.isRunCheckDue && terminals(session) == ids)
            #expect(session.run == nil && session.runClosed == [] && !session.showsWhatRuns)
            #expect(Set(w.calls.kinds.dropFirst(count)).subtracting(["info"]) == ["terminals", "device"])
            w.store.closeTab(id: tabs(session)[0].id)
            #expect(session.runClosed == [])
        }
    }
}
