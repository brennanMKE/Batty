// RemoteViewsGateTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Counts the channels a client asks for.
nonisolated final class CountingGatewayOpener: GatewayChannelOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var opens = 0
    var count: Int { lock.withLock { opens } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        lock.withLock { opens += 1 }
        completion(nil, "counting only")
    }
}

struct RemoteViewsGateTests {
    private let allOn = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true)

    private func gate(_ flags: FeatureFlags, optIn: Bool, hasPairedServer: Bool) -> Bool {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        return SettingsPreference.remoteViewsEnabled(flags: flags, defaults: testDefaults.defaults, hasPairedServer: hasPairedServer)
    }

    @Test func gateOnWithAllFour() {
        #expect(gate(allOn, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenRemoteViewsFlagOff() {
        var flags = allOn
        flags.remoteViews = false
        #expect(!gate(flags, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenRemoteTerminalsFlagOff() {
        var flags = allOn
        flags.remoteTerminals = false
        #expect(!gate(flags, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenOptInOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
        testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
    }

    @Test func gateOffWithNoPairedServer() {
        #expect(!gate(allOn, optIn: true, hasPairedServer: false))
    }

    @Test func gateDoesNotNeedKeepTerminalsRunning() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
    }

    // MARK: - Data subscriptions (#0869)

    private static let server = RemoteServerRef(pin: "aa11", name: "mini")

    @MainActor @Test func closedGateSubscribeReturnsNilAndOpensNoChannel() {
        let opener = CountingGatewayOpener()
        let client = GatewayClient(opener: opener, clock: TestClock())
        let data = GatewayRemoteData(client: client, isEnabled: { false })
        let subscription = data.subscribe(server: Self.server, open: CounterDataService.open(source: "a"), paused: false) { _ in
            Issue.record("a closed gate delivered an event")
        }
        #expect(subscription == nil)
        // Anything `subscribe` had queued on the client runs before this returns.
        client.queue.sync {}
        #expect(opener.count == 0)
    }

    @MainActor @Test func closedGateSendsNoDataMessage() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let statuses = AsyncMailbox<GatewayClient.Status>()
        client.observeStatus { statuses.put($0) }
        client.start()
        guard case .hello? = await peer.messages.next() else {
            Issue.record("expected hello")
            return
        }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: .failed(reason: "test"))))
        #expect(await statuses.next { if case .connected = $0 { true } else { false } } != nil)
        let data = GatewayRemoteData(client: client, isEnabled: { false })
        #expect(data.subscribe(server: Self.server, open: CounterDataService.open(source: "a"), paused: true) { _ in } == nil)
        let call = Task { try? await client.call(.servers) }
        guard case .request(let request)? = await peer.messages.next() else {
            Issue.record("expected the servers request to be the next frame")
            return
        }
        #expect(request.call == .servers)
        client.stop()
        _ = await call.value
    }
}
