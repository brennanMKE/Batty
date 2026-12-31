// RemoteViewsReturnTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryClient
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// From the user's sign-in, or the list of paired servers, to the views that
/// waited for it, through `AppStateStore` (#1282).
@MainActor
struct RemoteViewsReturnTests {
    private struct Fixture {
        let testDefaults = TestDefaults()
        let harness: RelayHarness
        let kit = SignInKit()
        let store: AppStateStore
        let events = AsyncMailbox<RemoteDataEvent>()
        let subscription: any RemoteDataSubscription

        /// A view whose server failed it with `error`, and the kind the view heard.
        init(failure: any Error, expecting kind: RemoteErrorKind) async throws {
            harness = try RelayHarness()
            try await harness.connect()
            harness.fake.failNextLink(with: failure)
            let defaults = testDefaults.defaults
            defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            let data = GatewayRemoteData(client: harness.client, isEnabled: { true })
            store = AppStateStore(preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), remoteViewData: data)
            store.accountSignIn = kit.store
            store.remoteServerDirectory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .unavailable("test") }, gateOn: { true }, localHostName: "x",
                                                                defaults: testDefaults.defaults, clock: TestClock())
            store.remoteCalls = FakeTargetedGatewayCalls()
            store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
            store.startRemoteTerminalRegistry()
            let events = events
            subscription = try #require(data.subscribe(server: RemoteDataSubscriptionsTests.server, open: CounterDataService.open(source: "a"), paused: false) { events.put($0) })
            guard case .needsUser(let error)? = await events.next(), error.kind == kind else {
                Issue.record("the view doesn't wait for the user")
                return
            }
        }

        func tearDown() {
            subscription.cancel()
            store.remoteTerminalRegistry.stop()
            harness.client.stop()
            testDefaults.tearDown()
        }
    }

    @Test func anySignInToTheAccountBringsTheViewsBack() async throws {
        let needed = GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "mini", recent: false, appUnavailable: false)
        let f = try await Fixture(failure: GatewaySignInError.signInRequired(needed), expecting: .signInRequired)
        defer { f.tearDown() }
        #expect(f.kit.presenter.urls.isEmpty)
        await f.kit.store.signIn(account: FakeOIDCServer.account, serverName: "mini", recent: false)
        #expect(await f.events.next() == .opened(RemoteDataSubscriptionsTests.opened))
    }

    @Test func aListWithTheServerBringsTheViewsBack() async throws {
        let f = try await Fixture(failure: BelfryDataError.disconnected(.policy(reason: BelfryCloseReason.deviceUnpaired)), expecting: .notPaired)
        defer { f.tearDown() }
        func list(_ pin: String) -> [GatewayPairedServer] {
            [GatewayPairedServer(pin: pin, name: "mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)]
        }
        f.store.remoteServerDirectory.replace(with: [])
        f.store.remoteServerDirectory.replace(with: list("bb22"))
        #expect(f.harness.fake.dataLinkOpenCount == 1)
        f.store.remoteServerDirectory.replace(with: list(RelayHarness.serverPin.hex))
        #expect(await f.events.next() == .opened(RemoteDataSubscriptionsTests.opened))
    }
}
