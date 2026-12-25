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
    /// `total`: when to stop waiting for Belfry, counted from the start.
    func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration, total: Duration) -> RemoteChannelOutcome
}

/// `noClient`, `clientLacksChannel`, `hostLacksChannel`, `noAnswer`, `notPermitted`, `refused`,
/// `unreachable` and `unsafeSocket` promise that nothing was done and nothing will be: `notify` then goes another way.
/// Anything less certain is `pending` or `unknown`.
nonisolated enum RemoteChannelOutcome: Equatable, Sendable {
    /// Batty's own answer, unread.
    case answer(Data)
    /// Belfry gave the request to no client: none controls the terminal.
    case noClient
    /// The client doesn't take these requests. `app`: what it calls itself, such as `Batty/1.6.5`.
    case clientLacksChannel(app: String?)
    /// Belfry has no route for these requests.
    case hostLacksChannel
    /// Belfry's own word that the client didn't take the request in time. The client may have seen
    /// it, but acts only after Belfry tells it to proceed.
    case noAnswer
    /// The client took the request, but its answer never came: it took too
    /// long, or its connection was lost. It may have been done.
    case pending
    /// The client declined without an answer from Batty.
    case declined
    case limited(anotherIsPending: Bool, retryAfterSeconds: Int?)
    /// Belfry doesn't take this process as part of the terminal.
    case notPermitted
    /// Belfry refused the request before giving it to a client.
    case refused(RefusedReason)
    /// The connection to Belfry failed before anything was written.
    case unreachable
    /// The socket can't be trusted with the terminal's secret, so nothing was sent.
    case unsafeSocket
    /// The request was sent, but how it ended isn't known: the connection was lost, the time ran
    /// out, or the reply can't be understood. It may have been done.
    case unknown

    enum RefusedReason: Equatable, Sendable {
        case terminalEnded
        case unknownTerminal
        case wrongSecret
        case invalidRequest
        case tooLarge
    }
}

nonisolated enum RemoteChannel {
    /// The way to the Batty showing this terminal, or nil when this build or the environment has none.
    static func live(environment: [String: String], channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt) -> (any RemoteChannelTransport)? {
        channelIsBuilt ? BelfryChannelTransport.make(environment: environment) : nil
    }
}
