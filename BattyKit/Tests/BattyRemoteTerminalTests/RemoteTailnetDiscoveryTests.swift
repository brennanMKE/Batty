// RemoteTailnetDiscoveryTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import BattyServe
import Foundation
import GatewayProtocol
import Testing

/// Answers `tailscale status --json` with a script; records each argv.
nonisolated final class ScriptedTailscaleRunner: TailscaleCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    let result: TailscaleCommandResult

    init(_ result: TailscaleCommandResult) {
        self.result = result
    }

    var calls: [[String]] { lock.withLock { recorded } }

    func run(executable: URL, arguments: [String], timeout: Duration) async -> TailscaleCommandResult {
        lock.withLock { recorded.append(arguments) }
        return result
    }
}

nonisolated struct RemoteTailnetDiscoveryTests {
    static let peer = GatewayDiscoveredServer(id: "tailnet:gordon.ts.net", name: "gordon", host: "gordon.ts.net", port: 7632,
                                              source: .tailnet(login: nil), txt: nil, matchedPins: [])

    @Test func missingExecutableIsNotInstalled() async {
        let runner = ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0))
        let calls = FakeGatewayCalls()
        let discovery = RemoteTailnetDiscovery(runner: runner, locate: { nil }, calls: calls)
        #expect(await discovery.candidates(port: 7632) == .notInstalled)
        #expect(runner.calls.isEmpty)
        #expect(calls.calls.isEmpty)
    }

    @Test func timeoutIsNotRunning() async {
        let runner = ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: -1, timedOut: true))
        let calls = FakeGatewayCalls()
        let discovery = RemoteTailnetDiscovery(runner: runner, locate: { FakeTailscaleRunner.executable }, calls: calls)
        #expect(await discovery.candidates(port: 7632) == .notRunning)
        #expect(calls.calls.isEmpty)
    }

    @Test func statusBytesForwardedToGateway() async {
        let runner = ScriptedTailscaleRunner(TailscaleCommandResult(exitCode: 0, stdout: TailscaleFixtures.withPeers))
        let calls = FakeGatewayCalls()
        calls.answer("tailnetCandidates", with: .success(.tailnet(.candidates([Self.peer]))))
        let discovery = RemoteTailnetDiscovery(runner: runner, locate: { FakeTailscaleRunner.executable }, calls: calls)
        #expect(await discovery.candidates(port: 7632) == .candidates([Self.peer]))
        #expect(runner.calls == [TailscaleArgs.status])
        #expect(calls.calls == [.tailnetCandidates(statusJSON: Data(TailscaleFixtures.withPeers.utf8), port: 7632)])
        calls.answer("tailnetCandidates", with: .success(.tailnet(.notRunning(state: "Stopped"))))
        #expect(await discovery.candidates(port: 7632) == .notRunning)
    }
}
