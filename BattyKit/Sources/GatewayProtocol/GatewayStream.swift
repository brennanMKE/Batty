// GatewayStream.swift

import BelfryProtocol
import Foundation

/// App to gateway: attach to a terminal on a paired server. `streamID` is
/// the app's, unique on its channel.
public nonisolated struct GatewayStreamOpen: Codable, Sendable, Equatable {
    public var streamID: UInt64
    public var target: GatewayServerTarget
    public var terminalID: String
    public var role: TerminalRole

    public init(streamID: UInt64, target: GatewayServerTarget, terminalID: String, role: TerminalRole) {
        self.streamID = streamID
        self.target = target
        self.terminalID = terminalID
        self.role = role
    }
}

/// App to gateway: detach. The terminal keeps running on the server.
public nonisolated struct GatewayStreamClose: Codable, Sendable, Equatable {
    public var streamID: UInt64

    public init(streamID: UInt64) {
        self.streamID = streamID
    }
}

/// Gateway to app: the stream is over. Sent once, never after the app's own
/// `streamClose`.
public nonisolated struct GatewayStreamEnded: Codable, Sendable, Equatable {
    public enum Reason: Codable, Sendable, Equatable {
        /// The server closed the stream normally after `replayEnd`, or after
        /// an `exited` frame.
        case finished
        /// The server sent an `error` frame before `replayEnd` and closed:
        /// the stream was refused. The text is the server's.
        case refused(String)
        /// The terminal doesn't exist on the server.
        case gone
        case failed(GatewayCallError)
    }

    public var streamID: UInt64
    public var reason: Reason
    /// The server's view of the terminal, when the gateway asked for it to
    /// classify the end.
    public var terminal: TerminalInfo?

    public init(streamID: UInt64, reason: Reason, terminal: TerminalInfo? = nil) {
        self.streamID = streamID
        self.reason = reason
        self.terminal = terminal
    }
}

/// A `streamData` payload: the 8-byte big-endian stream id, then one
/// `StreamFrame.encoded()` message. Binary, so output costs no JSON.
public nonisolated enum GatewayStreamData {
    public static let headerLength = 8

    public static func encode(streamID: UInt64, frame: Data) -> Data {
        var data = Data(capacity: headerLength + frame.count)
        withUnsafeBytes(of: streamID.bigEndian) { data.append(contentsOf: $0) }
        data.append(frame)
        return data
    }

    public static func decode(_ payload: Data) throws(GatewayFrameError) -> (streamID: UInt64, frame: Data) {
        guard payload.count > headerLength else { throw .malformed(.streamData) }
        let start = payload.startIndex
        let id = payload[start..<start + headerLength].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (id, Data(payload[(start + headerLength)...]))
    }
}
