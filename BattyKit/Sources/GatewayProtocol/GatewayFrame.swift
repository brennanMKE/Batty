// GatewayFrame.swift

import Foundation

public nonisolated enum GatewayProtocolVersion {
    public static let current = 12
    /// Bumped by hand when the gateway's behaviour changes; independent of
    /// the wire version.
    public static let gatewayVersion = "1306.2"
}

/// Unknown types are a decoding error, so a new type needs a version bump.
public nonisolated enum GatewayMessageType: UInt8, Sendable, CaseIterable {
    case hello = 1
    case helloAck = 2
    case status = 3
    case error = 4
    /// App to gateway: a `GatewayRequest`.
    case request = 5
    /// Gateway to app: the `GatewayResponse` to one request.
    case response = 6
    /// App to gateway: open a Belfry terminal stream (`GatewayStreamOpen`).
    case streamOpen = 7
    /// Both ways: one `StreamFrame` of an open stream, binary
    /// (`GatewayStreamData`).
    case streamData = 8
    /// App to gateway: detach from a stream (`GatewayStreamClose`).
    case streamClose = 9
    /// Gateway to app: a stream ended (`GatewayStreamEnded`).
    case streamEnded = 10
    /// App to gateway: subscribe to a Belfry data service (`GatewayDataOpen`).
    case dataOpen = 11
    /// Gateway to app: the server opened a subscription (`GatewayDataOpened`),
    /// again after every re-open.
    case dataOpened = 12
    /// App to gateway: stop sending until `dataResume` (`GatewayDataControl`).
    case dataPause = 13
    /// App to gateway: send again, starting with a fresh snapshot.
    case dataResume = 14
    /// App to gateway: end a subscription; no `dataEnded` follows.
    case dataClose = 15
    /// Gateway to app: one snapshot or events batch, binary (`GatewayDataPayload`).
    case dataPayload = 16
    /// Gateway to app: the connection dropped and the subscription is still
    /// alive (`GatewayDataInterrupted`).
    case dataInterrupted = 17
    /// Gateway to app: a subscription is over (`GatewayDataEnded`).
    case dataEnded = 18
    /// Gateway to app: a Bonjour discovery event (`GatewayDiscoveryEvent`).
    case discovery = 19
    /// Gateway to app: a bound server needs a token (`GatewayTokenRequest`).
    case tokenRequest = 20
    /// App to gateway: the answer (`GatewayTokenResponse`).
    case tokenResponse = 21
    /// Gateway to app: a live stream's server stopped answering, or answers
    /// again (`GatewayStreamSilence`). Only for an app whose hello has
    /// `hearsSilence`.
    case streamSilence = 22
}

public nonisolated enum GatewayFrameError: Error, Equatable {
    case oversize(UInt32)
    case empty
    case unknownType(UInt8)
    case malformed(GatewayMessageType)
}

/// One message on the app/gateway socket: a 4-byte big-endian length
/// covering the type byte and the payload, the type byte, then the payload.
public nonisolated struct GatewayFrame: Sendable, Equatable {
    /// Belfry's stream message limit. A terminal list is unbounded upstream; a
    /// response that would pass this is answered with `.responseTooLarge`.
    public static let maxFrameLength: UInt32 = 16 * 1024 * 1024
    static let headerLength = 4

    public var type: GatewayMessageType
    public var payload: Data

    public init(type: GatewayMessageType, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public func encoded() -> Data {
        let length = UInt32(1 + payload.count)
        var data = Data(capacity: Self.headerLength + Int(length))
        withUnsafeBytes(of: length.bigEndian) { data.append(contentsOf: $0) }
        data.append(type.rawValue)
        data.append(payload)
        return data
    }
}

/// Turns a byte stream into frames, whatever the read boundaries.
public nonisolated struct GatewayFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) throws(GatewayFrameError) -> [GatewayFrame] {
        buffer.append(data)
        var frames: [GatewayFrame] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= GatewayFrame.headerLength {
            let length = buffer[offset..<offset + GatewayFrame.headerLength].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard length > 0 else { throw .empty }
            guard length <= GatewayFrame.maxFrameLength else { throw .oversize(length) }
            let frameEnd = offset + GatewayFrame.headerLength + Int(length)
            guard buffer.endIndex >= frameEnd else { break }
            let typeByte = buffer[offset + GatewayFrame.headerLength]
            guard let type = GatewayMessageType(rawValue: typeByte) else { throw .unknownType(typeByte) }
            frames.append(GatewayFrame(type: type, payload: Data(buffer[(offset + GatewayFrame.headerLength + 1)..<frameEnd])))
            offset = frameEnd
        }
        if offset > buffer.startIndex {
            buffer = Data(buffer[offset...])
        }
        return frames
    }
}
