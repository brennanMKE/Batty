// GatewayData.swift

import BelfryProtocol
import Foundation

/// App to gateway: subscribe to `open` on a paired server. `subscriptionID`
/// is the app's, unique on its channel, in its own id space (not `streamID`'s).
/// A subscription opened `paused` gets `dataOpened` but no payloads, and asks
/// nothing of the server, until it is resumed.
public nonisolated struct GatewayDataOpen: Codable, Sendable, Equatable {
    public var subscriptionID: UInt64
    public var target: GatewayServerTarget
    public var open: DataOpen
    public var paused: Bool

    public init(subscriptionID: UInt64, target: GatewayServerTarget, open: DataOpen, paused: Bool = false) {
        self.subscriptionID = subscriptionID
        self.target = target
        self.open = open
        self.paused = paused
    }
}

/// App to gateway: pause, resume or close one subscription.
public nonisolated struct GatewayDataControl: Codable, Sendable, Equatable {
    public var subscriptionID: UInt64

    public init(subscriptionID: UInt64) {
        self.subscriptionID = subscriptionID
    }
}

/// Gateway to app: the server opened the subscription. Sent again after every
/// re-open, so it also means "live again".
public nonisolated struct GatewayDataOpened: Codable, Sendable, Equatable {
    public var subscriptionID: UInt64
    public var opened: DataOpened
    /// The server process's epoch; a new one means the server restarted.
    public var epoch: String

    public init(subscriptionID: UInt64, opened: DataOpened, epoch: String) {
        self.subscriptionID = subscriptionID
        self.opened = opened
        self.epoch = epoch
    }
}

/// Gateway to app: the subscription is still alive but delivers nothing for
/// now, in most cases because the connection to the server dropped. With `retrying` false the gateway waits for a resume,
/// because every subscriber is paused. With `error` `.dataRequestFailed`
/// (code `notPermitted`) the server refused the open for want of a
/// permission; the gateway opens it again after the server's next permissions
/// change, and `dataOpened` follows if that succeeds. `attempt` is 0 and
/// `retrying` false. With `.dataRequestFailed` (code `limit`, reason
/// `operationBudget`) the connection works, but this Mac opened too much at
/// once: the subscription waits its turn, `retrying` is true and `attempt` is
/// how often the server refused in a row. Reason `perDevice` is the same for a
/// subscription that was open before a drop, whose place the server still
/// counts as taken; after about a minute `dataEnded` follows.
public nonisolated struct GatewayDataInterrupted: Codable, Sendable, Equatable {
    public var subscriptionID: UInt64
    public var error: GatewayCallError
    public var attempt: Int
    public var retrying: Bool

    public init(subscriptionID: UInt64, error: GatewayCallError, attempt: Int, retrying: Bool) {
        self.subscriptionID = subscriptionID
        self.error = error
        self.attempt = attempt
        self.retrying = retrying
    }
}

/// How a data connection ended when reconnecting can't help.
public nonisolated enum GatewayDataDisconnect: Codable, Sendable, Equatable {
    /// Closed by the server's policy (1008) for a reason that is final
    /// (`BelfryPolicyClose`): not paired or unpaired, the account owner changed.
    case policy(reason: String)
    case protocolError(code: Int)
    /// The server needs its owner's sign-in.
    case unauthorized(GatewayAuthChallenge)
    /// The handshake got this status; 404 means the server has no `/v1/connect`.
    case http(status: Int)
    /// The server is bound and the app has no token for it.
    case signInRequired(GatewaySignInNeeded)
}

/// Gateway to app: the subscription is over. Sent once, never after the app's
/// own `dataClose`.
public nonisolated struct GatewayDataEnded: Codable, Sendable, Equatable {
    public enum Reason: Codable, Sendable, Equatable {
        /// The server refused the open; its code and message, verbatim.
        case refused(DataError)
        /// The server ended the subscription.
        case ended(DataEnded)
        /// The connection ended in a way that must not be retried.
        case disconnected(GatewayDataDisconnect)
        /// The gateway couldn't start it.
        case failed(GatewayCallError)
    }

    public var subscriptionID: UInt64
    public var reason: Reason

    public init(subscriptionID: UInt64, reason: Reason) {
        self.subscriptionID = subscriptionID
        self.reason = reason
    }
}

/// Gateway to app: one payload of a subscription. Binary: the big-endian
/// subscription id (8 bytes), the kind (1), `seq` (8) and `droppedHere` (8),
/// then the server's JSON untouched.
public nonisolated struct GatewayDataPayload: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case snapshot = 1
        case events = 2
    }

    public static let headerLength = 25

    public var subscriptionID: UInt64
    public var kind: Kind
    public var seq: UInt64
    /// Log records the gateway dropped for this subscriber since the last
    /// batch it delivered; always 0 for a snapshot.
    public var droppedHere: UInt64
    public var json: Data

    public init(subscriptionID: UInt64, kind: Kind, seq: UInt64, droppedHere: UInt64 = 0, json: Data) {
        self.subscriptionID = subscriptionID
        self.kind = kind
        self.seq = seq
        self.droppedHere = droppedHere
        self.json = json
    }

    public func encoded() -> Data {
        var data = Data(capacity: Self.headerLength + json.count)
        withUnsafeBytes(of: subscriptionID.bigEndian) { data.append(contentsOf: $0) }
        data.append(kind.rawValue)
        withUnsafeBytes(of: seq.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: droppedHere.bigEndian) { data.append(contentsOf: $0) }
        data.append(json)
        return data
    }

    /// An empty JSON body is malformed too.
    public init(decoding payload: Data) throws(GatewayFrameError) {
        guard payload.count > Self.headerLength else { throw .malformed(.dataPayload) }
        let start = payload.startIndex
        func integer(at offset: Int) -> UInt64 {
            payload[(start + offset)..<(start + offset + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        guard let kind = Kind(rawValue: payload[start + 8]) else { throw .malformed(.dataPayload) }
        self.init(subscriptionID: integer(at: 0), kind: kind, seq: integer(at: 9), droppedHere: integer(at: 17),
                  json: Data(payload[(start + Self.headerLength)...]))
    }
}
