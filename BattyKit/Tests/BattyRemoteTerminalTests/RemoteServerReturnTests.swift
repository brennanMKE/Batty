// RemoteServerReturnTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// From the registry's poll to the Tabs that gave up on that server, through
/// `AppStateStore` (#1281).
@MainActor
struct RemoteServerReturnTests {
    private typealias Base = RemoteTerminalBridgeTests

    private static let gordon = "aa11bb22cc33dd44"
    private static let joe = "bb22cc33dd44ee55"
    private nonisolated static let away = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "refused")
    /// `t1` is shown, `t2` listens, `t3` is in another Window and `t4` on Joe's server.
    private static let ids = ["t1", "t2", "t3", "t4"]

    private final class Fixture {
        let testDefaults = TestDefaults()
        let channel = FakeRemoteChannel()
        let calls = FakeTargetedGatewayCalls()
        let clock = TestClock()
        let store: AppStateStore

        init() {
            func session(_ terminals: [(String, String)]) -> HostLayoutSnapshot.Session {
                let tabs = terminals.map { pin, id in
                    HostLayoutSnapshot.Tab(id: UUID(), titleOverride: nil, remote: HostLayoutSnapshot.RemoteTab(serverPin: pin, terminalID: id, role: "controller"))
                }
                let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: tabs)
                return HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false,
                                                  isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
            }
            let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [
                HostLayoutSnapshot.Window(id: UUID(), sessions: [session([(gordon, "t1"), (gordon, "t2"), (joe, "t4")])]),
                HostLayoutSnapshot.Window(id: UUID(), sessions: [session([(gordon, "t3")])]),
            ])
            let defaults = testDefaults.defaults
            defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            let channel = channel
            store = AppStateStore(preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), layoutSnapshot: snapshot,
                                  remoteRestoreSpec: { server, request in RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock()) })
            store.isBattyActiveProvider = { false }
            store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "x",
                                                                defaults: TestDefaults().defaults, clock: TestClock())
            store.remoteCalls = calls
            store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: clock, wakeCenter: nil)
        }

        func tab(_ id: String) throws -> TabRuntime { try #require(store.remoteTabs().first { $0.remote?.terminalID == id }) }
        func bridge(_ id: String) throws -> RemoteTerminalBridge { try #require(tab(id).remoteBridge) }

        /// Every Tab is live, and the registry polls.
        func launch() async throws -> [String: FakeRemoteChannel.Open] {
            channel.reply(RemoteTerminalBridgeFixtures.serving(ids.map { RemoteTerminalBridgeFixtures.info($0) }, capabilities: RemoteTerminalBridgeFixtures.offered))
            calls.answer("terminals", pin: gordon, with: .success(.terminals([])))
            calls.answer("terminals", pin: joe, with: .success(.terminals([])))
            for id in ["t1", "t3", "t4"] { try bridge(id).handleResize(RemoteTerminalBridgeFixtures.grid) }
            store.startRemoteTerminalRegistry()
            store.remoteServerDirectory.replace(with: [gordon, joe].map {
                GatewayPairedServer(pin: $0, name: $0, pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: $0 == gordon ? "gordon" : "joe")
            })
            let opens = try await nextOpens(4)
            await awaitTaskBounded(store.remoteTerminalRegistry.launchTask)
            try #require(await clock.waitForSleepers(1))
            return opens
        }

        func nextOpens(_ count: Int) async throws -> [String: FakeRemoteChannel.Open] {
            var opens: [String: FakeRemoteChannel.Open] = [:]
            for _ in 0..<count {
                let open = try #require(await channel.opens.next())
                await (try bridge(open.terminalID)).pendingAttach?.value
                open.replay("")
                opens[open.terminalID] = open
            }
            return opens
        }

        /// The servers go away, and every Tab gives up.
        func lose(_ opens: [String: FakeRemoteChannel.Open]) async throws {
            channel.reply { _ in .failure(away) }
            for pin in [gordon, joe] { calls.answer("terminals", pin: pin, with: .failure(away)) }
            for (id, open) in opens {
                let bridge = try bridge(id)
                bridge.networkUnavailable()
                open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
                bridge.networkAvailable(trigger: .network)
                await bridge.pendingAttach?.value
                #expect(bridge.currentConnection == .unreachable)
            }
        }

        func poll() async throws {
            #expect(await clock.advance(by: RemoteTerminalRegistry.pollInterval) == 1)
            try #require(await clock.waitForSleepers(1))
        }

        func tearDown() {
            store.remoteTerminalRegistry.stop()
            for tab in store.remoteTabs() { tab.remoteBridge?.close() }
            testDefaults.tearDown()
        }
    }

    @Test func everyTabOfTheServerComesBackAfterOnePoll() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        try await f.lose(f.launch())
        try await f.poll()
        #expect(f.channel.opens.buffered.isEmpty)

        f.channel.reply(RemoteTerminalBridgeFixtures.serving(Self.ids.map { RemoteTerminalBridgeFixtures.info($0) }, capabilities: RemoteTerminalBridgeFixtures.offered))
        f.calls.answer("terminals", pin: Self.gordon, with: .success(.terminals([])))
        try await f.poll()
        let back = try await f.nextOpens(3)
        #expect(Set(back.keys) == ["t1", "t2", "t3"])
        for (id, open) in back {
            #expect(open.role == .controller)
            #expect(try f.bridge(id).currentConnection == .live(.controller))
        }
        // The one that nobody looks at sends no size.
        #expect(try #require(back["t2"]).handle.sent.buffered.isEmpty)

        // Joe's server is still away.
        try await f.poll()
        #expect(try f.bridge("t4").currentConnection == .unreachable)
        #expect(f.channel.opens.buffered.isEmpty)
    }

    /// Restored Tabs that never connected wait in their own line.
    @Test func anAnswerReachesTheLineOfTabsThatWereNeverShown() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        _ = try await f.launch()
        let listens = f.store.remoteControl.listens
        let tab = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: Self.gordon, name: "gordon"), request: .restore(terminalID: "t9", savedRole: .controller),
                                       channel: f.channel, clock: TestClock(), controls: f.store.remoteControl)
        defer { tab.close() }
        listens.giveUpForTesting(pin: Self.gordon)
        tab.start()
        #expect(listens.waitingPins == [Self.gordon])
        #expect(f.channel.opens.buffered.isEmpty)
        f.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info("t9")], capabilities: RemoteTerminalBridgeFixtures.offered))
        try await f.poll()
        let open = try #require(await f.channel.opens.next())
        #expect(open.terminalID == "t9")
        #expect(listens.waitingPins.isEmpty)
    }

    /// A Project's Tab without a terminal is in no list, so its bridge says that it waits.
    @Test func aTabThatGivesUpStartsThePoll() async throws {
        let f = RemoteCLIFixture()
        defer { f.tearDown() }
        let clock = TestClock()
        let registry = f.store.makeRemoteTerminalRegistry(clock: clock, wakeCenter: nil)
        f.store.remoteTerminalRegistry = registry
        defer { registry.stop() }
        let channel = FakeRemoteChannel()
        channel.reply { _ in .failure(Self.away) }
        let server = RemoteServerRef(pin: RemoteCLIFixture.gordon.pin, name: "gordon")
        let tab = try #require(f.store.openRemoteTerminal(RemoteTabSpec(server: server, request: .projectSlot(Base.slot), channel: channel, clock: TestClock())))
        let bridge = try #require(tab.remoteBridge)
        defer { bridge.close() }
        #expect(registry.pollTask == nil)
        bridge.networkUnavailable()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        await bridge.pendingAttach?.value
        bridge.networkAvailable(trigger: .network)
        await bridge.pendingAttach?.value
        #expect(bridge.currentConnection == .unreachable)
        await awaitTerminalStatePublish { registry.pollTask != nil }
        #expect(registry.pollablePins() == [server.pin])
        f.calls.answer("terminals", pin: server.pin, with: .success(.terminals([])))
        channel.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Base.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([Base.slotInfo("mine", client: nil)]))
            default: .success(.done)
            }
        }
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: RemoteTerminalRegistry.pollInterval) == 1)
        let open = try #require(await channel.opens.next())
        #expect(open.terminalID == "mine")
    }
}
