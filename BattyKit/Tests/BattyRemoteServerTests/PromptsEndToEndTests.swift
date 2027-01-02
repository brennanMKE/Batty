// PromptsEndToEndTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// Says all its lines at once and then stays.
nonisolated private struct SamplePrompts: PromptEventSource {
    let lines: [String]
    var isInstalled: Bool { true }

    func run(onLine: @escaping @Sendable (Data) -> Void) async {
        for line in lines { onLine(Data(line.utf8)) }
        let (stays, _) = AsyncStream<Void>.makeStream()
        for await _ in stays {}
    }
}

@MainActor
struct PromptsEndToEndTests {
    /// From the sample event lines of the `promptwatch` project, with its first `ready` last, so that
    /// the server's first snapshot has all of them. As the detector does, it lists every open prompt
    /// again right before `ready`, which drops the others. The processes don't exist, so no origin is known.
    private nonisolated static let sample = [
        #"{"v":1,"event":"appeared","time":"2026-12-28T20:15:04.000Z","id":"p-3f9c2a7be41d","firstSeen":"2026-12-28T20:15:04.000Z","kind":"folder","confidence":"certain","permission":"kTCCServiceSystemPolicyDesktopFolder","state":"visible","window":{"number":4711,"ownerPid":402,"ownerStart":1798470000000000}}"#,
        #"{"v":1,"event":"appeared","time":"2026-12-28T20:16:00.000Z","id":"p-81d0c65e92fa","firstSeen":"2026-12-28T20:16:00.000Z","kind":"privacy","state":"visible","window":{"number":4720,"ownerPid":402,"ownerStart":1798470000000000}}"#,
        #"{"v":1,"event":"updated","time":"2026-12-28T20:16:01.000Z","id":"p-81d0c65e92fa","kind":"camera","permission":"kTCCServiceCamera"}"#,
        #"{"v":1,"event":"cleared","time":"2026-12-28T20:16:20.000Z","id":"p-81d0c65e92fa"}"#,
        #"{"v":1,"event":"appeared","time":"2026-12-28T20:15:04.000Z","id":"p-3f9c2a7be41d","firstSeen":"2026-12-28T20:15:04.000Z","kind":"folder","confidence":"certain","permission":"kTCCServiceSystemPolicyDesktopFolder","state":"visible","window":{"number":4711,"ownerPid":402,"ownerStart":1798470000000000}}"#,
        #"{"v":1,"event":"appeared","time":"2026-12-28T20:17:00.000Z","id":"p-c4470b1fd3e8","firstSeen":"2026-12-28T20:17:00.000Z","kind":"keychain-or-password","state":"visible","window":{"number":4733,"ownerPid":510,"ownerStart":1798470000000000}}"#,
        #"{"v":1,"event":"ready","time":"2026-12-28T20:17:05.000Z"}"#,
    ]

    /// Through Belfry's own service, its server, the gateway and the store.
    @Test func belfrysSnapshotOfASampleReachesTheFeed() async throws {
        let provider = InMemoryTestPTYProvider()
        let watch = PromptWatch(source: SamplePrompts(lines: Self.sample), terminals: provider, enabled: true)
        let hub = DataHub(services: [PromptsDataService(watch: watch, terminals: provider)], limits: GatewayDataEndToEndTests.limits,
                          clock: TestDataClock(), epoch: "e1")
        let harness = try await EndToEndHarness(dataHub: hub, provider: provider)
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        testDefaults.defaults.set(true, forKey: SettingsPreference.promptAlertsKey)
        let store = AppStateStore(preferences: testDefaults.defaults,
                                  featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true, promptAlerts: true),
                                  remoteViewData: GatewayRemoteData(client: harness.client, isEnabled: { true }))
        store.remoteCalls = FakeTargetedGatewayCalls()
        store.promptClock = TestClock()
        store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), gateOn: { true }, localHostName: "x",
                                                            defaults: testDefaults.defaults, clock: TestClock())
        let pin = harness.target.pin
        store.remoteServerDirectory.replace(with: [GatewayPairedServer(
            pin: pin, name: "loopback", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)])
        store.remoteServerDirectory.noteInfo(pin: pin, ServerInfo(name: "loopback", serverVersion: "test", keyHash: pin, capabilities: ["prompts/1"]))

        let told = AsyncMailbox<Int>()
        let take = store.promptAlerts.onPrompts
        store.promptAlerts.onPrompts = { change, server, asOf in
            take?(change, server, asOf)
            told.put(change.new.count)
        }
        let tab = try #require(store.openRemoteTerminal(RemoteTabSpec(
            server: RemoteServerRef(pin: pin, name: "loopback"), request: .attach(terminalID: "t1", role: .controller),
            channel: FakeRemoteChannel(), clock: TestClock())))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        #expect(await told.next() == 2)
        #expect(store.bellFeed.entries.map(\.message) == [
            "macOS on loopback may be asking for access to the keychain or a password. It isn't known where it comes from.",
            "macOS on loopback asks for access to the Desktop folder. It isn't known where it comes from.",
        ], "the newest first")
        #expect(store.bellFeed.entries.allSatisfy { !$0.seen && $0.tabID == BellFeedEntry.systemID })
        #expect(store.promptAlerts.watchers == [pin: .running])

        store.preferences.set(false, forKey: SettingsPreference.promptAlertsKey)
        store.updatePromptAlerts()
        #expect(store.bellFeed.entries.isEmpty)
        store.remoteTerminalRegistry.stop()
        await watch.stop()
        await harness.shutdown()
    }
}
