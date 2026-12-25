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
    /// Attach as controller only if no other client controls the terminal
    /// (Belfry's `ifUncontrolled`); else the stream ends `.controlled`.
    public var ifUncontrolled: Bool
    /// The app's last-seen output offset (Belfry's `since`, 0 on a first
    /// attach). The gateway passes it on only to a server that lists
    /// `stream.replayTruncation`; the stream then opens with a
    /// `replayPosition` frame.
    public var since: UInt64?
    /// The app kept its screen up to `since` and joins the reply to it, so
    /// the server may send only what follows (Belfry's `resume`). Not implied
    /// by `since`: an app built before the flag resets and needs it all.
    public var resume: Bool
    /// Client-request tokens the app accepts (Belfry's `accept=`, `open/1`).
    /// The gateway passes them on only for a controller attach to a server
    /// that lists the token.
    public var accepts: [String]
    /// The app's name and version (Belfry's `app=`), sent with `accepts`.
    public var app: String?

    public init(streamID: UInt64, target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool = false, since: UInt64? = nil, resume: Bool = false, accepts: [String] = [], app: String? = nil) {
        self.streamID = streamID
        self.target = target
        self.terminalID = terminalID
        self.role = role
        self.ifUncontrolled = ifUncontrolled
        self.since = since
        self.resume = resume
        self.accepts = accepts
        self.app = app
    }

    private enum CodingKeys: String, CodingKey {
        case streamID, target, terminalID, role, ifUncontrolled, since, resume, accepts, app
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        streamID = try container.decode(UInt64.self, forKey: .streamID)
        target = try container.decode(GatewayServerTarget.self, forKey: .target)
        terminalID = try container.decode(String.self, forKey: .terminalID)
        role = try container.decode(TerminalRole.self, forKey: .role)
        // Absent from an open sent by an app built before the flag existed.
        ifUncontrolled = try container.decodeIfPresent(Bool.self, forKey: .ifUncontrolled) ?? false
        since = try container.decodeIfPresent(UInt64.self, forKey: .since)
        resume = try container.decodeIfPresent(Bool.self, forKey: .resume) ?? false
        accepts = try container.decodeIfPresent([String].self, forKey: .accepts) ?? []
        app = try container.decodeIfPresent(String.self, forKey: .app)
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
        /// Opened with `ifUncontrolled` and another client controls the
        /// terminal (Belfry 4002); nothing was attached.
        case controlled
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

/// Gateway to app: whether an open stream's server has stopped answering. The
/// stream stays open, and what is typed still goes into it.
public nonisolated struct GatewayStreamSilence: Codable, Sendable, Equatable {
    public var streamID: UInt64
    public var silent: Bool

    public init(streamID: UInt64, silent: Bool) {
        self.streamID = streamID
        self.silent = silent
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
