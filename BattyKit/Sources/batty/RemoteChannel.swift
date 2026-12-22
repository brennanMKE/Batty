// RemoteChannel.swift

import BattyCLICore
import Foundation

/// Carries one request from a remote terminal to the Batty showing it.
///
/// When this process ends, however it ends, the connection to Belfry must
/// close: that is what withdraws a question the user hasn't answered.
nonisolated protocol RemoteChannelTransport: Sendable {
    /// Sends one request and waits for its one outcome. Never retries.
    /// `limit`: how long the client may take after it received the request.
    func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration) -> RemoteChannelOutcome
}

nonisolated enum RemoteChannelOutcome: Equatable, Sendable {
    /// Batty's own answer, unread.
    case answer(Data)
    case noClient
    /// `app`: what the client calls itself, such as `Batty/1.6.5`.
    case clientLacksChannel(app: String?)
    case hostLacksChannel
    /// The client never received the request, so nothing was done.
    case noAnswer
    /// The client received the request, but its answer never came: it took too
    /// long, or a connection was lost. It may have been done.
    case pending
    case limited(anotherIsPending: Bool, retryAfterSeconds: Int?)
    /// Belfry doesn't take this process as part of the terminal.
    case notPermitted
    /// Nothing answers on Belfry's socket.
    case unreachable
}

nonisolated enum RemoteChannel {
    /// The way to the Batty showing this terminal, or nil when there is none.
    /// Has to agree with `RemoteVerbTable.channelIsBuilt`.
    static func live(environment: [String: String]) -> (any RemoteChannelTransport)? { nil }
}
