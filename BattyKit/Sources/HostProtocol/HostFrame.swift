// HostFrame.swift

import Foundation

public nonisolated enum HostProtocolVersion {
    public static let current = 1
    /// Bumped by hand when the helper's behaviour changes in a way worth
    /// seeing in the debug panel; independent of the wire version.
    public static let helperVersion = "0716.1"
}

public nonisolated enum HostMessageType: UInt8, Sendable, CaseIterable {
    case hello = 1
    case helloAck = 2
    case listSessions = 3
    case sessions = 4
    case create = 5
    case created = 6
    case attach = 7
    case attached = 8
    case detach = 9
    case input = 10
    case output = 11
    case snapshot = 12
    case resize = 13
    case setMetadata = 14
    case exited = 15
    case kill = 16
    case close = 17
    case forget = 18
    case heartbeat = 19
    case shutdown = 20
    case error = 21
    case restoreComplete = 22
}

public nonisolated enum HostFrameError: Error, Equatable {
    case oversize(UInt32)
    case empty
    case unknownType(UInt8)
    case malformed(HostMessageType)
}

/// One message on the wire: a 4-byte big-endian length covering the type byte
/// and the payload, the type byte, then the payload.
public nonisolated struct HostFrame: Sendable, Equatable {
    public static let maxFrameLength: UInt32 = 1024 * 1024
    /// Output is chunked well below `maxFrameLength`.
    public static let maxDataChunk = 64 * 1024
    static let headerLength = 4

    public var type: HostMessageType
    public var payload: Data

    public init(type: HostMessageType, payload: Data = Data()) {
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
public nonisolated struct HostFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ data: Data) throws -> [HostFrame] {
        buffer.append(data)
        var frames: [HostFrame] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= HostFrame.headerLength {
            let length = buffer[offset..<offset + HostFrame.headerLength].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard length > 0 else { throw HostFrameError.empty }
            guard length <= HostFrame.maxFrameLength else { throw HostFrameError.oversize(length) }
            let frameEnd = offset + HostFrame.headerLength + Int(length)
            guard buffer.endIndex >= frameEnd else { break }
            let typeByte = buffer[offset + HostFrame.headerLength]
            guard let type = HostMessageType(rawValue: typeByte) else { throw HostFrameError.unknownType(typeByte) }
            frames.append(HostFrame(type: type, payload: Data(buffer[(offset + HostFrame.headerLength + 1)..<frameEnd])))
            offset = frameEnd
        }
        if offset > buffer.startIndex {
            buffer = Data(buffer[offset...])
        }
        return frames
    }
}
