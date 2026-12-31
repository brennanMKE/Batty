// RemoteLocalhostResolverTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

private nonisolated final class RecordingProbe: HTTPProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var answer: ProbeResult

    init(_ answer: ProbeResult) { self.answer = answer }

    var probed: [String] { lock.withLock { recorded } }

    func setAnswer(_ answer: ProbeResult) { lock.withLock { self.answer = answer } }

    func probe(_ url: URL) async -> ProbeResult {
        lock.withLock {
            recorded.append(url.absoluteString)
            return answer
        }
    }
}

/// Answers only when the test says so, and ignores cancellation.
private nonisolated final class HeldProbe: HTTPProbing, @unchecked Sendable {
    let started = AsyncMailbox<CheckedContinuation<ProbeResult, Never>>()

    func probe(_ url: URL) async -> ProbeResult {
        await withCheckedContinuation { started.put($0) }
    }
}

@MainActor
struct RemoteLocalhostResolverTests {
    private static let pin = "aa11"
    private static let server = RemoteServerRef(pin: pin, name: "gordon")
    private static let named = GatewayServerAddress(kind: .manual, host: "Gordon.tail1234.ts.net", port: 7622)
    private static let local = GatewayServerAddress(kind: .bonjour, host: "Gordon.local", port: 7633)
    private static let info = GatewayReply.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: pin, capabilities: []))

    private let calls = FakeGatewayCalls()
    private let clock = TestClock()
    private let testDefaults = TestDefaults()

    private func directory(_ addresses: [GatewayServerAddress], localKeys: Set<String> = []) -> RemoteServerDirectory {
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "cameron",
                                              defaults: testDefaults.defaults, localKeyHashes: { localKeys })
        directory.replace(with: [GatewayPairedServer(pin: Self.pin, name: "gordon", pairedAt: Date(timeIntervalSince1970: 0), lastConnectedAt: nil,
                                                     addresses: addresses, lastWorkingAddress: nil)])
        return directory
    }

    private func resolver(_ addresses: [GatewayServerAddress] = [named], probe: any HTTPProbing, tailscale: Bool = false) -> RemoteLocalhostResolver {
        let runner = ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0, stdout: "{}"))
        let discovery = RemoteTailnetDiscovery(runner: runner, locate: { tailscale ? FakeTailscaleRunner.executable : nil }, calls: calls)
        return RemoteLocalhostResolver(directory: directory(addresses), calls: calls, discovery: discovery, probe: probe, clock: clock)
    }

    private func link(_ text: String = "http://localhost:3000/some/path?token=1#top") throws -> LoopbackLink {
        let url = try #require(URL(string: text))
        return try #require(LoopbackLink(url))
    }

    private static func peer(_ host: String, name: String, matched: [String] = []) -> GatewayDiscoveredServer {
        GatewayDiscoveredServer(id: "tailnet:\(host)", name: name, host: host, port: 7622, source: .tailnet(login: nil), txt: nil, matchedPins: matched)
    }

    @Test func recordedTailnetNameIsVerifiedThenProbed() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        let probe = RecordingProbe(.answered(status: 200))
        let result = await resolver([Self.local, Self.named], probe: probe).resolve(try link(), server: Self.server)
        #expect(result == .open(URL(string: "https://gordon.tail1234.ts.net:3000/some/path?token=1#top")!))
        #expect(calls.calls == [.info(GatewayServerTarget(pin: Self.pin, address: Self.named))])
        #expect(probe.probed == ["https://gordon.tail1234.ts.net:3000/"])
    }

    @Test func nameThatFailsTheKeyCheckIsNeverProbed() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .failure(.other("wrong key")))
        let probe = RecordingProbe(.answered(status: 200))
        #expect(await resolver(probe: probe).resolve(try link(), server: Self.server) == .notShared)
        #expect(probe.probed.isEmpty)
    }

    @Test func serverWithoutATailnetNameUsesDiscovery() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        calls.answer("tailnetCandidates", with: .success(.tailnet(.candidates([
            Self.peer("joe.tail1234.ts.net", name: "joe"),
            Self.peer("gordon.tail1234.ts.net", name: "Gordon"),
        ]))))
        let probe = RecordingProbe(.answered(status: 200))
        let result = await resolver([Self.local], probe: probe, tailscale: true).resolve(try link("http://localhost:3000"), server: Self.server)
        #expect(result == .open(URL(string: "https://gordon.tail1234.ts.net:3000")!))
        #expect(calls.calls.last == .info(GatewayServerTarget(
            pin: Self.pin, address: GatewayServerAddress(kind: .tailnet, host: "gordon.tail1234.ts.net", port: 7633))))
        #expect(calls.calls.count == 2)
    }

    @Test func peerTheGatewayMatchedIsUsed() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        calls.answer("tailnetCandidates", with: .success(.tailnet(.candidates([Self.peer("other.tail1234.ts.net", name: "other", matched: [Self.pin])]))))
        let address = GatewayServerAddress(kind: .manual, host: "100.64.0.1", port: 7622)
        let result = await resolver([address], probe: RecordingProbe(.answered(status: 200)), tailscale: true)
            .resolve(try link("http://localhost:3000"), server: Self.server)
        #expect(result == .open(URL(string: "https://other.tail1234.ts.net:3000")!))
    }

    @Test func noTailscaleIsNotShared() async throws {
        defer { testDefaults.tearDown() }
        let probe = RecordingProbe(.answered(status: 200))
        #expect(await resolver([Self.local], probe: probe).resolve(try link(), server: Self.server) == .notShared)
        #expect(await resolver([], probe: probe).resolve(try link(), server: Self.server) == .notShared)
        #expect(calls.calls.isEmpty)
        #expect(probe.probed.isEmpty)
    }

    @Test func formsThatServeCannotReachAreNotLookedUp() async throws {
        defer { testDefaults.tearDown() }
        let probe = RecordingProbe(.answered(status: 200))
        #expect(await resolver(probe: probe).resolve(try link("http://app.localhost:3000"), server: Self.server) == .notShared)
        #expect(calls.calls.isEmpty)
        #expect(probe.probed.isEmpty)
    }

    @Test(arguments: [400, 502, 503, 504])
    func gatewayErrorsFromTheProxyAreNoAnswer(status: Int) async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        #expect(await resolver(probe: RecordingProbe(.answered(status: status))).resolve(try link(), server: Self.server) == .noAnswer)
    }

    @Test(arguments: [200, 302, 401, 403, 404, 500])
    func otherStatusesOpen(status: Int) async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        let result = await resolver(probe: RecordingProbe(.answered(status: status))).resolve(try link("http://localhost:3000/"), server: Self.server)
        #expect(result == .open(URL(string: "https://gordon.tail1234.ts.net:3000/")!))
    }

    @Test func limitEndsASlowLookup() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        let probe = HeldProbe()
        let resolver = resolver(probe: probe)
        let link = try link()
        let lookup = Task { await resolver.resolve(link, server: Self.server) }
        let held = try #require(await probe.started.next())
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(2900)) == 0)
        #expect(await clock.advance(by: .milliseconds(100)) == 1)
        #expect(await lookup.value == .notShared)
        held.resume(returning: .answered(status: 200))
    }

    @Test func cancellingEndsALookupAtOnce() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        let probe = HeldProbe()
        let resolver = resolver(probe: probe)
        let link = try link()
        let lookup = Task { await resolver.resolve(link, server: Self.server) }
        let held = try #require(await probe.started.next())
        lookup.cancel()
        #expect(await lookup.value == .notShared)
        held.resume(returning: .answered(status: 200))
    }

    @Test func verifiedNameIsReusedAndForgottenAfterNoResponse() async throws {
        defer { testDefaults.tearDown() }
        calls.answer("info", with: .success(Self.info))
        let probe = RecordingProbe(.answered(status: 200))
        let resolver = resolver(probe: probe)
        let link = try link()
        _ = await resolver.resolve(link, server: Self.server)
        probe.setAnswer(.noResponse("refused"))
        #expect(await resolver.resolve(link, server: Self.server) == .notShared)
        #expect(calls.calls.count == 1)
        _ = await resolver.resolve(link, server: Self.server)
        #expect(calls.calls.count == 2)
        #expect(probe.probed.count == 3)
    }

    @Test func serverThatIsThisMacIsKnownByItsKey() async {
        defer { testDefaults.tearDown() }
        let directory = directory([Self.named], localKeys: [Self.pin])
        let resolver = RemoteLocalhostResolver(
            directory: directory, calls: calls,
            discovery: RemoteTailnetDiscovery(runner: ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0)), locate: { nil }, calls: calls),
            probe: RecordingProbe(.answered(status: 200)), clock: clock)
        #expect(!resolver.isThisMac(pin: Self.pin))
        await directory.refreshLocalServerKeys()
        #expect(resolver.isThisMac(pin: Self.pin))
        #expect(!resolver.isThisMac(pin: "bb22"))
    }
}
