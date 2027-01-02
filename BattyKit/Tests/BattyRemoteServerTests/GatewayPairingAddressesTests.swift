// GatewayPairingAddressesTests.swift

@testable import BattyGatewayCore
@testable import BattyGatewayTestSupport
@testable import BattyKitTestSupport
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct GatewayPairingAddressesTests {
    static let now = Date(timeIntervalSince1970: 1_850_000_000)
    static let pin = "aa11bb22cc33dd44ee55ff6600112233"
    static let local = GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7622, serviceName: "gordon")
    static let tailnet = GatewayServerAddress(kind: .manual, host: "gordon.tailnet.ts.net", port: 7632)

    let folder = PairedServerFolder()
    let starter = FakePINPairingStarter()
    let browser = FakeBonjourBrowser()
    let discovery: GatewayDiscovery
    let pairings: GatewayPairings

    init() {
        let discovery = GatewayDiscovery(browse: browser.browse, pairedPins: { [] })
        self.discovery = discovery
        pairings = GatewayPairings(startPairing: starter.starter, now: { Self.now },
                                   otherAddresses: { discovery.pairingAddresses(pin: $0, pairedAt: $1) })
    }

    private func pair(at address: GatewayServerAddress) async throws -> GatewayPairedServer? {
        let store = try folder.store()
        let session = FakePINPairingSession(pin: Self.pin, expiresAt: Self.now.addingTimeInterval(120))
        starter.enqueue(.success(session))
        guard case .success(.pairing(let offer)) = await pairings.start(GatewayPairStart(address: address, deviceName: "Cameron"), clientID: 1,
                                                                        identity: try DeviceIdentity.ephemeral(name: "gateway"), store: store) else {
            Issue.record("expected an offer")
            return nil
        }
        session.answer(.success(PairedDevice(pin: KeyPin(hex: Self.pin), name: "Gordon's Mac mini", pairedAt: Self.now)))
        guard case .success(.paired(let server)) = await pairings.submitPIN(handle: offer.handle, pin: "0420", shortName: nil, clientID: 1, store: store) else {
            Issue.record("expected paired")
            return nil
        }
        return store.server(pinHex: Self.pin) ?? server
    }

    @Test func bonjourPairingAlsoSavesTheTailnetAddress() async throws {
        discovery.learnTailnet(statusJSON: Data(TailscaleFixtures.withPeers.utf8), servers: [])
        let server = try await pair(at: Self.local)
        #expect(server?.addresses == [Self.local, GatewayServerAddress(kind: .tailnet, host: "gordon.tailnet.ts.net", port: 7622)])
        #expect(server?.lastWorkingAddress == nil)
    }

    @Test func tailnetPairingAlsoSavesTheBonjourAddress() async throws {
        let events = AsyncMailbox<GatewayDiscoveryEvent>()
        discovery.addInterest(clientID: 9) { events.put($0) }
        browser.yield(.found(DiscoveredServer(name: "gordon", host: "gordon.local", port: 7632, source: .bonjour(name: "gordon", domain: "local."),
                                              txt: BelfryServiceTXT(keyHash: Self.pin))))
        _ = await events.next()
        let server = try await pair(at: Self.tailnet)
        #expect(server?.addresses == [Self.tailnet, GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon")])
        discovery.removeInterest(clientID: 9)
    }

    @Test func withoutTailscaleOrBonjourPairingIsUnchanged() async throws {
        discovery.learnTailnet(statusJSON: Data(TailscaleFixtures.withPeers.utf8), servers: [])
        discovery.learnTailnet(statusJSON: Data(TailscaleFixtures.stopped.utf8), servers: [])
        let server = try await pair(at: Self.local)
        #expect(server?.addresses == [Self.local])
    }

    @Test func lostBonjourFindAddsNothingToATailnetPairing() async throws {
        let events = AsyncMailbox<GatewayDiscoveryEvent>()
        discovery.addInterest(clientID: 9) { events.put($0) }
        browser.yield(.found(DiscoveredServer(name: "gordon", host: "gordon.local", port: 7632, source: .bonjour(name: "gordon", domain: "local."),
                                              txt: BelfryServiceTXT(keyHash: Self.pin))))
        _ = await events.next()
        browser.yield(.lost(name: "gordon", domain: "local."))
        _ = await events.next()
        let server = try await pair(at: Self.tailnet)
        #expect(server?.addresses == [Self.tailnet])
        discovery.removeInterest(clientID: 9)
    }
}
