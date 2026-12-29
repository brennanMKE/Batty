// MCPUpdates.swift

import BattyCLICore
import BattyXPCCore
import Foundation

/// What `batty mcp` watches so that its tool list stays right while an agent runs for days.
nonisolated struct MCPUpdates: Sendable {
    /// The most `initialize` waits. An agent's start waits as long.
    static let limit = Duration.seconds(4)

    /// Asks the Batty showing a remote terminal, once at the start. Nil where there is none to ask.
    var askClient: (@Sendable () async -> RemoteClientTools?)?
    /// Returns when `initialize` has waited long enough.
    var limit: @Sendable () async -> Void
    /// The file that a tool call runs, as it is now; nil when it isn't there.
    var identity: @Sendable () -> ExecutableIdentity?
    /// Returns when a replaced file has had long enough to describe itself. Longer than the 4 seconds
    /// that `capabilities` asks a sleeping Mac.
    var reloadLimit: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(15)) }

    static func live(executableURL: URL, environment: [String: String]) -> MCPUpdates {
        var askClient: (@Sendable () async -> RemoteClientTools?)?
        if let channel = RemoteChannel.live(environment: environment) {
            askClient = { await ask(channel, environment: environment) }
        }
        return MCPUpdates(
            askClient: askClient,
            limit: { try? await Task.sleep(for: Self.limit) },
            identity: { ExecutableIdentity.read(executableURL) })
    }

    private static func ask(_ channel: any RemoteChannelTransport, environment: [String: String]) async -> RemoteClientTools? {
        await withCheckedContinuation { continuation in
            // Blocks for as long as the answer takes.
            DispatchQueue.global(qos: .userInitiated).async {
                let status = RemoteClientStatus.report(environment: environment, channel: channel)
                continuation.resume(returning: status.map { RemoteClientTools($0) })
            }
        }
    }
}
