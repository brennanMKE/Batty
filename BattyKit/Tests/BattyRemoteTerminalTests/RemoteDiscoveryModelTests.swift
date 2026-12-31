// RemoteDiscoveryModelTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import BattyServe
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Hands out streams the test feeds; counts subscribes and their ends.
nonisolated final class FakeDiscoveryHub: RemoteDiscoverySubscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<GatewayDiscoveryEvent>.Continuation] = []
    private var finishes = false
    let subscribed = AsyncMailbox<Int>()
    let ended = AsyncMailbox<Int>()

    /// Each new stream ends at once, so a browse that subscribes returns.
    func finishOnSubscribe() { lock.withLock { finishes = true } }

    var subscribeCount: Int { lock.withLock { continuations.count } }

    func subscribe() -> AsyncStream<GatewayDiscoveryEvent> {
        let (stream, continuation) = AsyncStream<GatewayDiscoveryEvent>.makeStream()
        let (number, finish) = lock.withLock {
            continuations.append(continuation)
            return (continuations.count, finishes)
        }
        let ended = ended
        continuation.onTermination = { _ in ended.put(number) }
        subscribed.put(number)
        if finish { continuation.finish() }
        return stream
    }

    func send(_ event: GatewayDiscoveryEvent) {
        lock.withLock { continuations.last }?.yield(event)
    }
}

@MainActor
struct RemoteDiscoveryModelTests {
    static let flagOn = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)
    static let flagOff = FeatureFlags(sharedProjectImages: false, remoteTerminals: false)
    static let pin = "aa11bb22cc33dd44"

    static func bonjour(_ name: String, txt: GatewayDiscoveredTXT? = GatewayDiscoveredTXT(protocolMin: 1, protocolMax: 1, keyHashPrefix: "ff", variant: "prod", compatible: true),
                        matched: [String] = []) -> GatewayDiscoveredServer {
        GatewayDiscoveredServer(id: GatewayDiscoveredServer.bonjourID(name: name, domain: "local."), name: name, host: "\(name).local", port: 7632,
                                source: .bonjour(serviceName: name, domain: "local."), txt: txt, matchedPins: matched)
    }

    static func peer(_ name: String, matched: [String] = []) -> GatewayDiscoveredServer {
        GatewayDiscoveredServer(id: GatewayDiscoveredServer.tailnetID(host: "\(name).ts.net"), name: name, host: "\(name).ts.net", port: 7632,
                                source: .tailnet(login: "me@example.com"), txt: nil, matchedPins: matched)
    }

    let hub = FakeDiscoveryHub()
    let runner = ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0, stdout: TailscaleFixtures.withPeers))
    let calls = FakeGatewayCalls()
    private let testDefaults = TestDefaults()

    private func model(flags: FeatureFlags = flagOn, optIn: Bool = true, locate: @escaping @Sendable () -> URL? = { FakeTailscaleRunner.executable },
                       runner: ScriptedTailscaleRunner? = nil) -> RemoteDiscoveryModel {
        testDefaults.defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let tailnet = RemoteTailnetDiscovery(runner: runner ?? self.runner, locate: locate, calls: calls)
        return RemoteDiscoveryModel(hub: hub, tailnet: tailnet, defaults: testDefaults.defaults, flags: flags, variant: .beta)
    }

    @Test func browseDoesNothingWithGateOff() async {
        for (flags, optIn) in [(Self.flagOff, true), (Self.flagOn, false)] {
            let model = model(flags: flags, optIn: optIn)
            model.findNearby()
            await model.browse()
            #expect(hub.subscribeCount == 0)
        }
    }

    @Test func browseDoesNothingBeforeFindNearby() async {
        let model = model()
        #expect(!model.wantsBrowse)
        hub.finishOnSubscribe()
        await model.browse()
        await model.refreshTailnet()
        #expect(hub.subscribeCount == 0)
        #expect(runner.calls.isEmpty)
    }

    @Test func findNearbyRecordsConsentAndBrowses() async {
        let model = model()
        model.findNearby()
        #expect(model.wantsBrowse)
        #expect(testDefaults.defaults.bool(forKey: SettingsPreference.remoteDiscoveryUsedKey))
        let task = Task { await model.browse() }
        #expect(await hub.subscribed.next() == 1)
        task.cancel()
        await task.value
        // A later session starts with the consent already given.
        let later = RemoteDiscoveryModel(hub: hub, tailnet: RemoteTailnetDiscovery(runner: runner, locate: { nil }, calls: calls),
                                         defaults: testDefaults.defaults, flags: Self.flagOn, variant: .beta)
        #expect(later.wantsBrowse)
    }

    @Test func cancellingBrowseUnsubscribes() async {
        let model = model()
        model.findNearby()
        let task = Task { await model.browse() }
        #expect(await hub.subscribed.next() == 1)
        task.cancel()
        await task.value
        #expect(await hub.ended.next() == 1)
        #expect(model.nearbyFound.isEmpty)
    }

    @Test func foundAndLostUpdateNearby() {
        let model = model()
        model.apply(.found(Self.bonjour("gordon")))
        model.apply(.found(Self.bonjour("annie")))
        #expect(model.nearby(pairedPins: []).map(\.title) == ["annie", "gordon"])
        model.apply(.lost(id: GatewayDiscoveredServer.bonjourID(name: "gordon", domain: "local.")))
        #expect(model.nearby(pairedPins: []).map(\.title) == ["annie"])
    }

    @Test func pairedMatchBecomesRowHintNotCandidate() {
        let model = model()
        model.apply(.found(Self.bonjour("gordon", matched: [Self.pin])))
        #expect(model.nearby(pairedPins: [Self.pin]).isEmpty)
        #expect(model.nearby(pairedPins: []).count == 1)
        #expect(model.hint(pin: Self.pin) == "Found nearby at gordon.local")
        #expect(model.hint(pin: "bb22") == nil)
    }

    @Test func incompatibleAndMalformedAreNotAddable() {
        let incompatible = RemoteDiscoveryModel.candidate(
            Self.bonjour("old", txt: GatewayDiscoveredTXT(protocolMin: 900, protocolMax: 901, keyHashPrefix: "ff", variant: nil, compatible: false)), pairedPins: [])
        let supported = BelfryProtocolVersion.supported
        #expect(incompatible.status == .incompatible("Speaks Belfry protocol 900–901; this Mac speaks \(supported.lowerBound)–\(supported.upperBound)."))
        let malformed = RemoteDiscoveryModel.candidate(Self.bonjour("junk", txt: nil), pairedPins: [])
        #expect(malformed.status == .incompatible("Its advertisement couldn't be read."))
        #expect(RemoteDiscoveryModel.candidate(Self.bonjour("gordon"), pairedPins: []).status == .addable)
        #expect(RemoteDiscoveryModel.candidate(Self.peer("gordon"), pairedPins: []).status == .addable)
    }

    @Test func betaVariantTitle() {
        let beta = Self.bonjour("gordon", txt: GatewayDiscoveredTXT(protocolMin: 1, protocolMax: 1, keyHashPrefix: "ff", variant: "beta", compatible: true))
        #expect(RemoteDiscoveryModel.candidate(beta, pairedPins: []).title == "gordon (Beta)")
        #expect(RemoteDiscoveryModel.candidate(Self.bonjour("gordon"), pairedPins: []).title == "gordon")
    }

    @Test func prefillCleansTheComputerName() {
        #expect(RemoteDiscoveryModel.prefill(Self.bonjour("gordon"), localHostName: "Cam\u{202E}eron\u{200B}", taken: []).deviceName == "Cam eron")
        let long = String(repeating: "m", count: 63) + "\u{200B}" + String(repeating: "x", count: 6)
        let name = RemoteDiscoveryModel.prefill(Self.bonjour("gordon"), localHostName: long, taken: []).deviceName
        #expect(name.count <= 64)
        #expect(name == String(repeating: "m", count: 63))
    }

    @Test func addPrefillCarriesHostPortKindAndUniqueName() {
        let draft = RemoteDiscoveryModel.prefill(Self.bonjour("gordon"), localHostName: "Cameron", taken: ["gordon-beta"])
        #expect(draft.host == "gordon.local")
        #expect(draft.port == "7632")
        #expect(draft.shortName == "gordon-beta-2")
        #expect(draft.deviceName == "Cameron")
        #expect(draft.parsedAddress() == .success(GatewayServerAddress(kind: .bonjour, host: "gordon.local", port: 7632, serviceName: "gordon")))
        let tailnet = RemoteDiscoveryModel.prefill(Self.peer("annie"), localHostName: "Cameron", taken: [])
        #expect(tailnet.shortName == "annie-beta")
        #expect(tailnet.parsedAddress() == .success(GatewayServerAddress(kind: .tailnet, host: "annie.ts.net", port: 7632)))
    }

    @Test func tailnetListsPeersAndHints() async {
        let model = model()
        model.findNearby()
        calls.answer("tailnetCandidates", with: .success(.tailnet(.candidates([Self.peer("gordon", matched: [Self.pin]), Self.peer("annie")]))))
        await model.refreshTailnet()
        #expect(runner.calls == [TailscaleArgs.status])
        #expect(calls.calls == [.tailnetCandidates(statusJSON: Data(TailscaleFixtures.withPeers.utf8), port: 7632)])
        #expect(model.tailnetPeers(pairedPins: [Self.pin]).map(\.title) == ["annie"])
        #expect(model.hint(pin: Self.pin) == "On your tailnet as gordon.ts.net")
        #expect(model.tailnetLine == nil)
    }

    @Test func tailnetNotInstalledShowsOneLine() async {
        let model = model(locate: { nil })
        model.findNearby()
        await model.refreshTailnet()
        #expect(model.tailnetLine == "Tailscale isn't installed on this Mac.")
        #expect(model.tailnetFound.isEmpty)
        #expect(runner.calls.isEmpty)
    }

    @Test func tailnetNotRunningShowsOneLine() async {
        let model = model()
        model.findNearby()
        calls.answer("tailnetCandidates", with: .success(.tailnet(.notRunning(state: "Stopped"))))
        await model.refreshTailnet()
        #expect(model.tailnetLine == "Tailscale isn't running or isn't signed in.")
    }

    @Test func tailnetNeverRunsWithGateOff() async {
        for (flags, optIn) in [(Self.flagOff, true), (Self.flagOn, false)] {
            let model = model(flags: flags, optIn: optIn)
            model.findNearby()
            await model.refreshTailnet()
        }
        #expect(runner.calls.isEmpty)
        #expect(calls.calls.isEmpty)
    }

    @Test func localNetworkDeniedShowsOneCaption() {
        let model = model()
        model.apply(.found(Self.bonjour("gordon")))
        model.apply(.localNetworkDenied)
        #expect(model.browseFailure == "Local Network access is off for \(ServiceNames.Variant.beta.appProductName); turn it on in System Settings › Privacy & Security › Local Network.")
        #expect(model.nearbyFound.isEmpty)
        model.apply(.found(Self.bonjour("gordon")))
        #expect(model.browseFailure == nil)
    }
}
