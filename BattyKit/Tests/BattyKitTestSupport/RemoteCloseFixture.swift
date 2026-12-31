// RemoteCloseFixture.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattySystemSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Time that passes only when a test ends one sleep.
nonisolated final class RemoteCloseClock: SchedulingClock, @unchecked Sendable {
    struct Sleep: Sendable {
        let duration: Duration
        fileprivate let over = AsyncMailbox<Bool>()
        func end() { over.put(true) }
    }

    let sleeps = AsyncMailbox<Sleep>()
    var now: Date { Date(timeIntervalSince1970: 0) }
    var uptime: Duration { .zero }

    func sleep(for duration: Duration) async {
        let sleep = Sleep(duration: duration)
        sleeps.put(sleep)
        await withTaskCancellationHandler { _ = await sleep.over.next() } onCancel: { sleep.over.put(false) }
    }

    func sleepStrictly(for duration: Duration) async { await sleep(for: duration) }

    func next(_ duration: Duration) async -> Sleep? { await sleeps.next { $0.duration == duration } }
}

/// A store with a remote Tab on `t1`, and a server that answers what a close
/// asks. By default the terminal is the user's alone and idle.
@MainActor
final class RemoteCloseFixture {
    static let server = RemoteFinishing.server
    nonisolated static let me = TerminalCreator.device(name: "This Mac", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash)
    nonisolated static let ownStream = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t1", client: "batty"))

    let data = FakeRemoteData()
    let calls = GatedGatewayCalls()
    let channel = FakeRemoteChannel()
    let clock = RemoteCloseClock()
    let tabClock = TestClock(now: Date(timeIntervalSince1970: 1_000))
    let base: RemoteCreateFixture
    private(set) var stream: FakeRemoteChannel.Open?

    var store: AppStateStore { base.store }
    var window: WindowRuntime { base.window }

    /// Another terminal like it.
    static func terminal(_ id: String, _ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
        var info = RemoteTerminalBridgeFixtures.info(id, controller: "This Mac", controlledBy: me,
                                                  stream: ControllerStreamName.of(GatewayStreamName.of(terminalID: id, client: "batty")))
        change(&info)
        return info
    }

    nonisolated static func terminal(_ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
        var info = RemoteTerminalBridgeFixtures.info(controller: "This Mac", controlledBy: me, stream: ownStream)
        change(&info)
        return info
    }

    nonisolated static let device = DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash, permissions: ["controlOwn"])
    nonisolated static let unreachable = GatewayCallError.gatewayUnavailable(reason: "test")

    init() {
        base = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe], remoteViewData: data)
        store.terminateHandler = {}
        store.belfryClientName = "batty"
        store.remoteCalls = calls
        store.remoteCloseClock = clock
        store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        calls.answer("device", with: .success(.device(Self.device)))
        runs("zsh", "-zsh")
    }

    func tearDown() { base.tearDown() }

    func lists(_ terminals: [TerminalInfo]) { calls.answer("terminals", with: .success(.terminals(terminals))) }

    /// What is in front when the server is asked.
    func runs(_ name: String, _ commandLine: String? = nil) {
        data.puts(inFront: name, commandLine)
    }

    /// What End Remote Terminal… asks through the Tab's own channel.
    func answersEnd(others: Int = 0) {
        let events = stream?.events
        channel.reply { call in
            if case .terminals = call { return .success(.terminals([Self.terminal { $0.observerCount = others }])) }
            if RemoteFinishing.isTerminate(call) { events?(.frame(.exited(code: 0, runtimeMilliseconds: 1))) }
            return .success(.done)
        }
    }

    /// A live Tab whose terminal the registry has listed as `listed`.
    func open(listed: TerminalInfo = terminal(), role: TerminalRole = .controller, _ change: (inout RemoteTabSpec) -> Void = { _ in }) async throws -> TabRuntime {
        var spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: role), channel: channel, clock: tabClock)
        change(&spec)
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: base.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        await bridge.pendingAttach?.value
        stream = open
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        lists([listed])
        await store.remoteTerminalRegistry.refresh(pins: [Self.server.pin])
        return tab
    }

    /// The same, and ⌘W would end the terminal.
    func openAlone() async throws -> TabRuntime {
        let tab = try await open()
        try #require(store.closeEffect(of: tab) == .ends)
        return tab
    }

    // MARK: Several Tabs

    static let joe = RemoteServerRef(pin: "bb22", name: "joe")
    private(set) var channels: [String: FakeRemoteChannel] = [:]
    private var listed: [TerminalInfo] = []
    /// What is in front, by terminal. Those not named are idle; nil never answers.
    var programs: [String: String?] = [:]
    /// The terminals whose server answers at once, but not what runs.
    var untold: Set<String> = []

    /// One more live Tab in the first Pane, on its own channel. Its terminal is
    /// the user's alone unless `change` says otherwise, and its end is answered.
    func add(_ id: String, on server: RemoteServerRef = server, listed change: (inout TerminalInfo) -> Void = { _ in }) async throws -> TabRuntime {
        let channel = FakeRemoteChannel()
        channels[id] = channel
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: id, role: .controller), channel: channel, clock: tabClock)
        let tab = try #require(store.openRemoteTerminal(spec, inPaneID: base.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        await bridge.pendingAttach?.value
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        channel.reply { call in
            if RemoteFinishing.isTerminate(call) { open.events(.frame(.exited(code: 0, runtimeMilliseconds: 1))) }
            return .success(.done)
        }
        listed.append(Self.terminal(id, change))
        lists(listed)
        data.onSubscribe = { [unowned self] subscription in
            let params = subscription.open.params.flatMap { try? BelfryJSON.decoder().decode(ProcessParams.self, from: JSONEncoder().encode($0)) }
            if case .terminal(let id)? = params?.target, untold.contains(id) { return subscription.send(.snapshot(seq: 1, json: Data())) }
            guard case .terminal(let id)? = params?.target, let name = programs[id, default: "zsh"] else { return }
            let json = try? RemoteDataFixtures.json(encoding: BelfryProtocol.ProcessSnapshot(
                runState: .running, pid: 42, process: RemoteDataFixtures.processDetail(name: name, commandLine: name == "zsh" ? "-zsh" : name),
                sampledAt: RemoteDataFixtures.processSampledAt))
            subscription.send(.snapshot(seq: 1, json: json ?? Data()))
        }
        await store.remoteTerminalRegistry.refresh(pins: [server.pin])
        return tab
    }

    /// The server says it from now on.
    func changes(_ id: String, _ change: (inout TerminalInfo) -> Void) {
        for index in listed.indices where listed[index].id == id { change(&listed[index]) }
        lists(listed)
    }

    var allListed: [TerminalInfo] { listed }

    func addLocal(isBusy: Bool) -> TabRuntime {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        tab.needsConfirmCloseOverride = isBusy
        base.firstPane.tabs.append(tab)
        return tab
    }

    /// Waits until a close of several Tabs needs nothing more from here.
    func settle() async {
        for group in window.closesSeveral { await group.task?.value }
    }

    /// The Tabs of the first Pane; none once its Session is gone.
    var tabs: [TabRuntime] { window.sessions.first?.tree.allPanes.first?.tabs ?? [] }
    var keptID: UUID { base.firstPane.tabs[0].id }

    /// Close Other Tabs, on the first Tab.
    func closeOthers() async {
        window.requestCloseOtherTabs(paneID: base.firstPane.id, keepingTabID: keptID)
        await settle()
    }

    /// Close on the first Session, in the Sidebar.
    func closeSession() async {
        guard let session = window.sessions.first else { Issue.record("no Session"); return }
        window.requestRemoveSession(id: session.id, endsRemote: true)
        await settle()
    }

    /// The terminals that were asked to end.
    var ended: [String] {
        channels.filter { $0.value.calls.buffered.contains(where: RemoteFinishing.isTerminate) }.map(\.key).sorted()
    }

    /// The same as `expectNoEnd`, for all Tabs. `bridges` are taken before the close.
    func expectNoneEnded(_ bridges: [RemoteTerminalBridge?], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(ended.isEmpty && ends == 0, sourceLocation: sourceLocation)
        #expect(bridges.allSatisfy { $0 != nil && $0?.serverEnd == nil }, sourceLocation: sourceLocation)
        #expect(window.closesSeveral.isEmpty && store.remoteClosesInFlight.isEmpty, sourceLocation: sourceLocation)
        #expect(store.remoteEndsInFlight.isEmpty && store.remoteListEndsInFlight.isEmpty, sourceLocation: sourceLocation)
    }

    func has(_ tab: TabRuntime) -> Bool { store.remoteTabs().contains { $0 === tab } }

    /// ⌘W, and what it does until it needs nothing more from here.
    func close(_ tab: TabRuntime) async {
        window.requestCloseTab(id: tab.id)
        await store.remoteClosesInFlight[tab.id]?.task?.value
    }

    /// ⌘W on a terminal that ends as soon as it is asked to.
    func endsWhenAsked() {
        let events = stream?.events
        channel.reply { call in
            if RemoteFinishing.isTerminate(call) { events?(.frame(.exited(code: 0, runtimeMilliseconds: 1))) }
            return .success(.done)
        }
    }

    /// Every end that was sent, by a Tab or for a listed terminal.
    var ends: Int { (channel.calls.buffered + calls.received.buffered).count(where: RemoteFinishing.isTerminate) }

    /// Nothing was sent, is on its way, or can still come.
    func expectNoEnd(_ tab: TabRuntime, _ bridge: RemoteTerminalBridge?, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(ends == 0, sourceLocation: sourceLocation)
        #expect(bridge?.serverEnd == nil, sourceLocation: sourceLocation)
        #expect(store.remoteClosesInFlight.isEmpty, sourceLocation: sourceLocation)
        #expect(store.remoteEndsInFlight.isEmpty && store.remoteListEndsInFlight.isEmpty, sourceLocation: sourceLocation)
    }
}

extension FakeRemoteData {
    /// Answers each look at a terminal at once: an idle shell unless told otherwise.
    static func inFront(_ name: String = "zsh", _ commandLine: String? = "-zsh") -> FakeRemoteData {
        let data = FakeRemoteData()
        data.puts(inFront: name, commandLine)
        return data
    }

    func puts(inFront name: String, _ commandLine: String? = nil) {
        let json = try? RemoteDataFixtures.json(encoding: BelfryProtocol.ProcessSnapshot(
            runState: .running, pid: 42, process: RemoteDataFixtures.processDetail(name: name, commandLine: commandLine ?? name),
            sampledAt: RemoteDataFixtures.processSampledAt))
        onSubscribe = { $0.send(.snapshot(seq: 1, json: json ?? Data())) }
    }
}

extension RemoteTabModel {
    /// The chip of a Tab whose close would keep the terminal.
    func chipIndicator(title: String) -> BattyTabChip.RemoteIndicator {
        chipIndicator(title: title, closeEffect: keepsRunningOnServer ? .disconnects : .onlyCloses)
    }
}
