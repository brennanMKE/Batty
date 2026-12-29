// RemoteTailnetDiscovery.swift

import BattyServe
import Foundation
import GatewayProtocol

nonisolated enum RemoteTailnetResult: Sendable, Equatable {
    case notInstalled
    case notRunning
    case candidates([GatewayDiscoveredServer])
    case failed(String)
}

/// Finds this user's online tailnet peers: runs `tailscale status --json`
/// and has the gateway parse it with Belfry's `TailnetStatus`. Runs only when
/// called; it has no timer.
nonisolated struct RemoteTailnetDiscovery: Sendable {
    var runner: any TailscaleCommandRunning
    var locate: @Sendable () -> URL?
    var calls: any GatewayCalling

    /// The production runner, or the in-memory fake under
    /// `BATTY_UI_TEST_FAKE_TAILSCALE`, so UI tests never run the real binary.
    static func make(environment: [String: String] = ProcessInfo.processInfo.environment, calls: any GatewayCalling = GatewayClient.shared) -> RemoteTailnetDiscovery {
        switch environment[TailnetSharing.fakeEnvironmentVar] {
        case "running":
            return RemoteTailnetDiscovery(runner: UITestTailscaleRunner(), locate: { URL(fileURLWithPath: "/fake/tailscale") }, calls: calls)
        case "absent":
            return RemoteTailnetDiscovery(runner: UITestTailscaleRunner(), locate: { nil }, calls: calls)
        default:
            return RemoteTailnetDiscovery(runner: ProcessTailscaleCommandRunner(), locate: { TailscaleExecutableLocator.locate() }, calls: calls)
        }
    }

    func candidates(port: UInt16) async -> RemoteTailnetResult {
        guard let executable = locate() else { return .notInstalled }
        let result = await runner.run(executable: executable, arguments: TailscaleArgs.status, timeout: TailnetSharing.commandTimeout)
        guard !result.timedOut else { return .notRunning }
        do throws(GatewayCallError) {
            guard case .tailnet(let reply) = try await calls.call(.tailnetCandidates(statusJSON: Data(result.stdout.utf8), port: port)) else {
                return .failed(String(localized: "The background helper sent an unexpected reply."))
            }
            switch reply {
            case .candidates(let list): return .candidates(list)
            case .notRunning: return .notRunning
            case .unreadable: return .notRunning
            }
        } catch {
            return .failed(RemoteTerminalError(error, operation: .list, serverName: RemoteTerminalError.genericServerName).message)
        }
    }
}
