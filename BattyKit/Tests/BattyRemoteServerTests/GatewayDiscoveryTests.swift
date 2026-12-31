// GatewayDiscoveryTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Plays `BelfryBrowser.browse()`: each browse is a stream the test feeds,
/// and its end (the consumer stopped) is reported as an event.
nonisolated final class FakeBonjourBrowser: @unchecked Sendable {
    typealias Continuation = AsyncThrowingStream<BelfryBrowser.Event, any Error>.Continuation

    private let lock = NSLock()
    private var continuations: [Continuation] = []
    /// The browse number, each time one starts.
    let starts = AsyncMailbox<Int>()
    /// The browse number, each time one stops.
    let stops = AsyncMailbox<Int>()

    var startCount: Int { lock.withLock { continuations.count } }

    var browse: GatewayDiscovery.Browse {
        { self.make() }
    }

    private func make() -> AsyncThrowingStream<BelfryBrowser.Event, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: BelfryBrowser.Event.self, throwing: (any Error).self)
        let number = lock.withLock {
            continuations.append(continuation)
            return continuations.count
        }
        let stops = stops
        continuation.onTermination = { _ in stops.put(number) }
        starts.put(number)
        return stream
    }

    private var current: Continuation? { lock.withLock { continuations.last } }

    func yield(_ event: BelfryBrowser.Event) {
        current?.yield(event)
    }

    func fail(_ error: any Error) {
        current?.finish(throwing: error)
    }
}

nonisolated struct GatewayDiscoveryTests {
    static let pin = "aa11bb22cc33dd44ee55ff6600112233"
    static let otherPin = "ff00ee11dd22cc33bb44aa5500112233"

    static func gordon(txt: BelfryServiceTXT? = BelfryServiceTXT(keyHash: pin, variant: .beta)) -> DiscoveredServer {
        DiscoveredServer(name: "gordon", host: "gordon.local", port: 7632, source: .bonjour(name: "gordon", domain: "local."), txt: txt)
    }

    static let gordonID = GatewayDiscoveredServer.bonjourID(name: "gordon", domain: "local.")

    private func make(_ browser: FakeBonjourBrowser, pins: [String] = [pin]) -> GatewayDiscovery {
        GatewayDiscovery(browse: browser.browse, pairedPins: { pins })
    }

    private func inbox(_ discovery: GatewayDiscovery, client: UInt64) -> AsyncMailbox<GatewayDiscoveryEvent> {
        let box = AsyncMailbox<GatewayDiscoveryEvent>()
        discovery.addInterest(clientID: client) { box.put($0) }
        return box
    }

    private func found(_ event: GatewayDiscoveryEvent?) -> GatewayDiscoveredServer? {
        if case .found(let server)? = event { return server }
        return nil
    }

    @Test func firstInterestStartsOneBrowseAndLastStopsIt() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        #expect(!discovery.isBrowsing)
        _ = inbox(discovery, client: 1)
        #expect(await browser.starts.next() == 1)
        _ = inbox(discovery, client: 2)
        #expect(browser.startCount == 1)
        discovery.removeInterest(clientID: 1)
        #expect(discovery.isBrowsing)
        discovery.removeInterest(clientID: 2)
        #expect(!discovery.isBrowsing)
        #expect(await browser.stops.next() == 1)
    }

    @Test func secondClientSharesTheBrowse() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let first = inbox(discovery, client: 1)
        let second = inbox(discovery, client: 2)
        browser.yield(.found(Self.gordon()))
        #expect(found(await first.next())?.id == Self.gordonID)
        #expect(found(await second.next())?.id == Self.gordonID)
        #expect(browser.startCount == 1)
        discovery.removeInterest(clientID: 1)
        discovery.removeInterest(clientID: 2)
    }

    @Test func newInterestGetsCachedFoundSnapshot() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let first = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        #expect(found(await first.next())?.id == Self.gordonID)
        let late = inbox(discovery, client: 2)
        let snapshot = found(late.buffered.first)
        #expect(snapshot?.id == Self.gordonID)
        #expect(snapshot?.host == "gordon.local")
        discovery.removeInterest(clientID: 1)
        discovery.removeInterest(clientID: 2)
    }

    @Test func foundCarriesMatchedPinsFromTXTPrefix() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser, pins: [Self.pin, Self.otherPin])
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        let server = found(await box.next())
        #expect(server?.matchedPins == [Self.pin])
        #expect(server?.source == .bonjour(serviceName: "gordon", domain: "local."))
        #expect(server?.address == GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon"))
        discovery.removeInterest(clientID: 1)
    }

    @Test func malformedTXTRelaysWithNilTXT() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon(txt: nil)))
        let server = found(await box.next())
        #expect(server != nil)
        #expect(server?.txt == nil)
        #expect(server?.matchedPins == [])
        discovery.removeInterest(clientID: 1)
    }

    @Test func incompatibleRangeMarkedNotCompatible() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon(txt: BelfryServiceTXT(protocolRange: 900...901, keyHash: Self.pin))))
        let txt = found(await box.next())?.txt
        #expect(txt?.compatible == false)
        #expect(txt?.protocolMin == 900)
        #expect(txt?.protocolMax == 901)
        browser.yield(.found(Self.gordon()))
        #expect(found(await box.next())?.txt?.compatible == true)
        discovery.removeInterest(clientID: 1)
    }

    @Test func betaVariantRelayedAndUnknownVariantNil() async throws {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        #expect(found(await box.next())?.txt?.variant == "beta")
        let unknown = try #require(BelfryServiceTXT(pairs: ["txtvers": "1", "pmin": "1", "pmax": "1", "kh": "aa11", "variant": "gamma"]))
        browser.yield(.found(Self.gordon(txt: unknown)))
        let server = found(await box.next())
        #expect(server?.txt != nil)
        #expect(server?.txt?.variant == nil)
        discovery.removeInterest(clientID: 1)
    }

    @Test func lostRemovesFromCache() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        _ = await box.next()
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)).count == 1)
        browser.yield(.lost(name: "gordon", domain: "local."))
        #expect(await box.next() == .lost(id: Self.gordonID))
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)).isEmpty)
        let late = inbox(discovery, client: 2)
        #expect(late.buffered.isEmpty)
        discovery.removeInterest(clientID: 1)
        discovery.removeInterest(clientID: 2)
    }

    @Test func policyDeniedReportsLocalNetworkDenied() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let box = inbox(discovery, client: 1)
        #expect(await browser.starts.next() == 1)
        browser.fail(BelfryBrowser.Error.dnsService(-65570))
        #expect(await box.next() == .localNetworkDenied)
        #expect(!discovery.isBrowsing)
        // Never retried by itself; the next interest starts it again.
        #expect(browser.startCount == 1)
        _ = inbox(discovery, client: 2)
        #expect(await browser.starts.next() == 2)
        browser.fail(BelfryBrowser.Error.dnsService(-65537))
        #expect(await box.next() == .failed(reason: "Bonjour error -65537"))
        discovery.removeInterest(clientID: 1)
        discovery.removeInterest(clientID: 2)
    }

    @Test func liveAddressesReturnsOnlyMatchingBonjour() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser, pins: [Self.pin, Self.otherPin])
        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        browser.yield(.found(DiscoveredServer(name: "pi", host: "pi.local", port: 7622, source: .bonjour(name: "pi", domain: "local."),
                                              txt: BelfryServiceTXT(keyHash: Self.otherPin))))
        browser.yield(.found(DiscoveredServer(name: "junk", host: "junk.local", port: 7622, source: .bonjour(name: "junk", domain: "local."), txt: nil)))
        for _ in 0..<3 { _ = await box.next() }
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)) == [
            GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon"),
        ])
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.otherPin)).map(\.host) == ["pi.local"])
        #expect(discovery.liveAddresses(pin: KeyPin(hex: "0123456789abcdef0123")).isEmpty)
        discovery.removeInterest(clientID: 1)
    }

    @Test func droppedClientRemovesItsInterest() async throws {
        let browser = FakeBonjourBrowser()
        let harness = try RelayHarness(browse: browser.browse)
        let events = AsyncMailbox<GatewayDiscoveryEvent>()
        harness.client.observeDiscovery { events.put($0) }
        try await harness.connect()
        #expect(try await harness.call(.discoveryStart).get() == .done)
        #expect(await browser.starts.next() == 1)
        browser.yield(.found(Self.gordon(txt: BelfryServiceTXT(keyHash: RelayHarness.serverPin.hex))))
        let server = found(await events.next())
        #expect(server?.id == Self.gordonID)
        #expect(server?.matchedPins == [RelayHarness.serverPin.hex])
        harness.client.stop()
        #expect(await browser.stops.next() == 1)
        #expect(!harness.service.discovery.isBrowsing)
    }

    @Test func discoveryStopEndsTheBrowse() async throws {
        let browser = FakeBonjourBrowser()
        let harness = try RelayHarness(browse: browser.browse)
        try await harness.connect()
        #expect(try await harness.call(.discoveryStart).get() == .done)
        #expect(await browser.starts.next() == 1)
        #expect(try await harness.call(.discoveryStop).get() == .done)
        #expect(await browser.stops.next() == 1)
        harness.client.stop()
    }

    @Test func tailnetCandidatesCallTeachesTheGatewayTailnetAddresses() async throws {
        let harness = try RelayHarness(seedAddress: GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7622, serviceName: "gordon"))
        try await harness.connect()
        _ = try await harness.call(.tailnetCandidates(statusJSON: Data(TailscaleFixtures.withPeers.utf8), port: 7632)).get()
        #expect(harness.service.discovery.liveAddresses(pin: RelayHarness.serverPin) == [
            GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7622),
        ])
        harness.client.stop()
    }

    @Test func liveAddressesAddLearnedTailnetAfterBonjour() async {
        let browser = FakeBonjourBrowser()
        let discovery = make(browser)
        let servers = [GatewayPairedServer(pin: Self.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 1_800_000_000), lastConnectedAt: nil,
                                           addresses: [GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon")],
                                           lastWorkingAddress: nil)]
        let tailnet = GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7632)
        discovery.learnTailnet(statusJSON: Data(TailscaleFixtures.withPeers.utf8), servers: servers)
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)) == [tailnet])

        let box = inbox(discovery, client: 1)
        browser.yield(.found(Self.gordon()))
        _ = await box.next()
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)) == [
            GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon"), tailnet,
        ])
        discovery.removeInterest(clientID: 1)
        #expect(await browser.stops.next() == 1)
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)) == [tailnet])

        discovery.learnTailnet(statusJSON: Data(TailscaleFixtures.stopped.utf8), servers: servers)
        #expect(discovery.liveAddresses(pin: KeyPin(hex: Self.pin)).isEmpty)
    }
}

nonisolated struct GatewayDiscoveryTailnetTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func candidates(_ json: String, servers: [GatewayPairedServer] = []) -> GatewayTailnetCandidates {
        GatewayDiscovery.tailnetCandidates(statusJSON: Data(json.utf8), port: 7632, servers: servers)
    }

    @Test func runningStatusListsSameUserOnlinePeers() {
        guard case .candidates(let list) = candidates(TailscaleFixtures.withPeers) else {
            Issue.record("expected candidates")
            return
        }
        #expect(list.map(\.host) == ["gordon.tailnet.ts.net"])
        #expect(list.first?.name == "gordon")
        #expect(list.first?.port == 7632)
        #expect(list.first?.id == "tailnet:gordon.tailnet.ts.net")
        #expect(list.first?.source == .tailnet(login: "me@example.com"))
        #expect(list.first?.txt == nil)
        #expect(list.first?.matchedPins == [])
    }

    @Test func notRunningStatusRepliesNotRunning() {
        #expect(candidates(TailscaleFixtures.stopped) == .notRunning(state: "Stopped"))
        #expect(candidates(TailscaleFixtures.loggedOut) == .notRunning(state: "NeedsLogin"))
    }

    @Test func garbageRepliesUnreadable() {
        #expect(candidates(TailscaleFixtures.malformed) == .unreadable)
        #expect(candidates("") == .unreadable)
    }

    @Test func peerMatchesPairedServerByRecordedHost() {
        let paired = GatewayPairedServer(pin: "aa11", name: "gordon", pairedAt: Self.date, lastConnectedAt: nil,
                                         addresses: [GatewayServerAddress(kind: .manual, host: "Gordon.Tailnet.ts.net", port: 7632)], lastWorkingAddress: nil)
        let other = GatewayPairedServer(pin: "bb22", name: "pi", pairedAt: Self.date, lastConnectedAt: nil,
                                        addresses: [GatewayServerAddress(kind: .manual, host: "pi.local", port: 7632)], lastWorkingAddress: nil)
        guard case .candidates(let list) = candidates(TailscaleFixtures.withPeers, servers: [paired, other]) else {
            Issue.record("expected candidates")
            return
        }
        #expect(list.first?.matchedPins == ["aa11"])
    }

    private static func server(_ pin: String, _ host: String, port: UInt16 = 7622, kind: GatewayServerAddress.Kind = .bonjour) -> GatewayPairedServer {
        GatewayPairedServer(pin: pin, name: host, pairedAt: date, lastConnectedAt: nil,
                            addresses: [GatewayServerAddress(kind: kind, host: host, port: port)], lastWorkingAddress: nil)
    }

    private func learned(_ json: String, _ servers: [GatewayPairedServer]) -> [String: [GatewayServerAddress]] {
        GatewayDiscovery.tailnetAddresses(statusJSON: Data(json.utf8), servers: servers)
    }

    @Test func bonjourPairedServerLearnsItsTailnetAddressByName() {
        #expect(learned(TailscaleFixtures.withPeers, [Self.server("aa11", "gordon.local")]) == [
            "aa11": [GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7622)],
        ])
    }

    @Test func tailnetAddressesSkipOfflineAndOtherUsersPeers() {
        #expect(learned(TailscaleFixtures.withPeers, [Self.server("bb22", "pi.local"), Self.server("cc33", "shared.local")]).isEmpty)
    }

    @Test func tailnetAddressesMatchRecordedHostToo() {
        #expect(learned(TailscaleFixtures.withPeers, [Self.server("aa11", "Gordon.Tailnet.ts.net", port: 7632, kind: .manual)]) == [
            "aa11": [GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7632)],
        ])
    }

    @Test func tailnetAddressesAreEmptyWithoutARunningTailscale() {
        let servers = [Self.server("aa11", "gordon.local")]
        for json in [TailscaleFixtures.stopped, TailscaleFixtures.loggedOut, TailscaleFixtures.malformed, ""] {
            #expect(learned(json, servers).isEmpty)
        }
    }

    @Test func settingsMatchingIsUnchangedForBonjourPairedServers() {
        guard case .candidates(let list) = candidates(TailscaleFixtures.withPeers, servers: [Self.server("aa11", "gordon.local")]) else {
            Issue.record("expected candidates")
            return
        }
        #expect(list.first?.matchedPins == [])
    }
}
