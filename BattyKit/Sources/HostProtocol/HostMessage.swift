// HostMessage.swift

import Foundation

/// One Terminal Session as the helper reports it. `id` is the Tab's id.
public nonisolated struct HostSessionInfo: Codable, Sendable, Equatable {
    public enum State: Codable, Sendable, Equatable {
        case running
        case exited(status: Int32)
        /// Being shut down: signalled and not yet reaped.
        case closing
    }

    public var id: UUID
    public var pid: Int32
    public var title: String?
    public var cwd: String?
    public var cols: UInt16
    public var rows: UInt16
    public var createdAt: Date
    public var state: State
    public var clientMetadata: Data?
    public var bufferedBytes: Int
    public var attached: Bool
    /// Only in `attached`: the bytes received of the input stream that the
    /// request named. Nil means unknown, never none.
    public var inputReceived: UInt64?
    /// What rang while no client was attached. The `attached` that carries it
    /// is the last to: the helper then forgets it. Missing from an older helper.
    public var missedAlerts: MissedAlerts?

    public init(id: UUID, pid: Int32, title: String? = nil, cwd: String? = nil, cols: UInt16, rows: UInt16, createdAt: Date, state: State, clientMetadata: Data? = nil, bufferedBytes: Int = 0, attached: Bool = false, inputReceived: UInt64? = nil, missedAlerts: MissedAlerts? = nil) {
        self.id = id
        self.pid = pid
        self.title = title
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.createdAt = createdAt
        self.state = state
        self.clientMetadata = clientMetadata
        self.bufferedBytes = bufferedBytes
        self.attached = attached
        self.inputReceived = inputReceived
        self.missedAlerts = missedAlerts
    }
}

public nonisolated enum HostErrorCode: String, Codable, Sendable {
    case protocolMismatch
    case helloRequired
    case spawnFailed
    case unknownSession
    case malformed
    /// A paste for `sessionID` was refused as a whole: too much input is
    /// waiting there. The Terminal Session goes on.
    case inputRefused
}

public nonisolated struct HostHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var clientKind: String

    public init(protocolVersion: Int, clientKind: String) {
        self.protocolVersion = protocolVersion
        self.clientKind = clientKind
    }
}

public nonisolated struct HostHelloAck: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var helperVersion: String
    public var helperPID: Int32
    /// Missing from helpers that cut input past 1 MiB unread.
    public var keepsAllInput: Bool?

    public init(protocolVersion: Int, helperVersion: String, helperPID: Int32, keepsAllInput: Bool? = nil) {
        self.protocolVersion = protocolVersion
        self.helperVersion = helperVersion
        self.helperPID = helperPID
        self.keepsAllInput = keepsAllInput
    }
}

/// One client's input for one Terminal Session, across the connections it is
/// sent on, so that the helper can say how much of it has arrived.
public nonisolated struct HostInputStream: Codable, Sendable, Equatable {
    public var id: UUID
    /// None of its input has gone to any connection yet. A stream that isn't
    /// new and that the helper doesn't know has an unknown count, not 0.
    public var isNew: Bool

    public init(id: UUID, isNew: Bool) {
        self.id = id
        self.isNew = isNew
    }
}

public nonisolated struct HostCreate: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var spec: SpawnSpec
    public var xpixel: UInt16
    public var ypixel: UInt16
    public var clientMetadata: Data?
    /// Missing from older clients.
    public var inputStream: HostInputStream?

    public init(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16 = 0, ypixel: UInt16 = 0, clientMetadata: Data? = nil, inputStream: HostInputStream? = nil) {
        self.sessionID = sessionID
        self.spec = spec
        self.xpixel = xpixel
        self.ypixel = ypixel
        self.clientMetadata = clientMetadata
        self.inputStream = inputStream
    }
}

public nonisolated struct HostResize: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var cols: UInt16
    public var rows: UInt16
    public var xpixel: UInt16
    public var ypixel: UInt16

    public init(sessionID: UUID, cols: UInt16, rows: UInt16, xpixel: UInt16 = 0, ypixel: UInt16 = 0) {
        self.sessionID = sessionID
        self.cols = cols
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
    }
}

public nonisolated struct HostExited: Codable, Sendable, Equatable {
    public var sessionID: UUID
    /// The exit code, or 128 plus the terminating signal.
    public var status: Int32
    public var runtimeMilliseconds: UInt64

    public init(sessionID: UUID, status: Int32, runtimeMilliseconds: UInt64) {
        self.sessionID = sessionID
        self.status = status
        self.runtimeMilliseconds = runtimeMilliseconds
    }
}

public nonisolated struct HostErrorReply: Codable, Sendable, Equatable {
    public var code: HostErrorCode
    public var message: String
    public var sessionID: UUID?

    public init(code: HostErrorCode, message: String, sessionID: UUID? = nil) {
        self.code = code
        self.message = message
        self.sessionID = sessionID
    }
}

/// Every protocol v1 message. `input`, `output` and `snapshot` carry raw
/// bytes after a 16-byte session id; the rest are JSON.
public nonisolated enum HostMessage: Sendable, Equatable {
    case hello(HostHello)
    case helloAck(HostHelloAck)
    case listSessions
    case sessions([HostSessionInfo])
    case create(HostCreate)
    /// `inputReceived` as in `HostSessionInfo`.
    case created(sessionID: UUID, pid: Int32, inputReceived: UInt64? = nil)
    case attach(sessionID: UUID, inputStream: HostInputStream? = nil)
    /// Sent after the snapshot, before live output.
    case attached(HostSessionInfo)
    case detach(sessionID: UUID)
    case input(sessionID: UUID, Data)
    case output(sessionID: UUID, Data)
    case snapshot(sessionID: UUID, Data)
    case resize(HostResize)
    case setMetadata(sessionID: UUID, Data?)
    case exited(HostExited)
    case kill(sessionID: UUID, signal: Int32)
    /// The Tab is gone: shut the Terminal Session down and drop it.
    case close(sessionID: UUID)
    /// Drop an exited record the client has shown.
    case forget(sessionID: UUID)
    case heartbeat
    /// Close every Terminal Session, then exit.
    case shutdown
    case error(HostErrorReply)
    /// The client's restore pass is over; `claimed` are the ids it attached
    /// or is attaching. Unclaimed ones whose program has ended are dropped
    /// after a grace window; running ones stay.
    case restoreComplete(claimed: [UUID])

    public var type: HostMessageType {
        switch self {
        case .hello: .hello
        case .helloAck: .helloAck
        case .listSessions: .listSessions
        case .sessions: .sessions
        case .create: .create
        case .created: .created
        case .attach: .attach
        case .attached: .attached
        case .detach: .detach
        case .input: .input
        case .output: .output
        case .snapshot: .snapshot
        case .resize: .resize
        case .setMetadata: .setMetadata
        case .exited: .exited
        case .kill: .kill
        case .close: .close
        case .forget: .forget
        case .heartbeat: .heartbeat
        case .shutdown: .shutdown
        case .error: .error
        case .restoreComplete: .restoreComplete
        }
    }

    private struct SessionRef: Codable {
        var sessionID: UUID
    }

    private struct Attach: Codable {
        var sessionID: UUID
        var inputStream: HostInputStream?
    }

    private struct Created: Codable {
        var sessionID: UUID
        var pid: Int32
        var inputReceived: UInt64?
    }

    private struct Sessions: Codable {
        var sessions: [HostSessionInfo]
    }

    private struct Metadata: Codable {
        var sessionID: UUID
        var blob: Data?
    }

    private struct Kill: Codable {
        var sessionID: UUID
        var signal: Int32
    }

    private struct Claimed: Codable {
        var claimed: [UUID]
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private static func json(_ value: some Encodable) -> Data {
        // Every payload type here is plain Codable data; encoding can't fail.
        (try? encoder.encode(value)) ?? Data()
    }

    private static func dataPayload(_ id: UUID, _ bytes: Data) -> Data {
        var payload = Data(capacity: 16 + bytes.count)
        withUnsafeBytes(of: id.uuid) { payload.append(contentsOf: $0) }
        payload.append(bytes)
        return payload
    }

    public func frame() -> HostFrame {
        let payload: Data
        switch self {
        case .hello(let value): payload = Self.json(value)
        case .helloAck(let value): payload = Self.json(value)
        case .listSessions, .heartbeat, .shutdown: payload = Data()
        case .sessions(let list): payload = Self.json(Sessions(sessions: list))
        case .create(let value): payload = Self.json(value)
        case .created(let id, let pid, let received): payload = Self.json(Created(sessionID: id, pid: pid, inputReceived: received))
        case .attach(let id, let stream): payload = Self.json(Attach(sessionID: id, inputStream: stream))
        case .detach(let id), .close(let id), .forget(let id): payload = Self.json(SessionRef(sessionID: id))
        case .attached(let info): payload = Self.json(info)
        case .input(let id, let bytes), .output(let id, let bytes), .snapshot(let id, let bytes): payload = Self.dataPayload(id, bytes)
        case .resize(let value): payload = Self.json(value)
        case .setMetadata(let id, let blob): payload = Self.json(Metadata(sessionID: id, blob: blob))
        case .exited(let value): payload = Self.json(value)
        case .kill(let id, let signal): payload = Self.json(Kill(sessionID: id, signal: signal))
        case .error(let value): payload = Self.json(value)
        case .restoreComplete(let claimed): payload = Self.json(Claimed(claimed: claimed))
        }
        return HostFrame(type: type, payload: payload)
    }

    public func encoded() -> Data {
        frame().encoded()
    }

    public init(frame: HostFrame) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let payload = frame.payload
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            do {
                return try decoder.decode(type, from: payload)
            } catch {
                throw HostFrameError.malformed(frame.type)
            }
        }
        func data() throws -> (UUID, Data) {
            guard payload.count >= 16 else { throw HostFrameError.malformed(frame.type) }
            var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: payload.prefix(16)) }
            return (UUID(uuid: raw), Data(payload.dropFirst(16)))
        }
        switch frame.type {
        case .hello: self = .hello(try decode(HostHello.self))
        case .helloAck: self = .helloAck(try decode(HostHelloAck.self))
        case .listSessions: self = .listSessions
        case .sessions: self = .sessions(try decode(Sessions.self).sessions)
        case .create: self = .create(try decode(HostCreate.self))
        case .created:
            let value = try decode(Created.self)
            self = .created(sessionID: value.sessionID, pid: value.pid, inputReceived: value.inputReceived)
        case .attach:
            let value = try decode(Attach.self)
            self = .attach(sessionID: value.sessionID, inputStream: value.inputStream)
        case .attached: self = .attached(try decode(HostSessionInfo.self))
        case .detach: self = .detach(sessionID: try decode(SessionRef.self).sessionID)
        case .input:
            let (id, bytes) = try data()
            self = .input(sessionID: id, bytes)
        case .output:
            let (id, bytes) = try data()
            self = .output(sessionID: id, bytes)
        case .snapshot:
            let (id, bytes) = try data()
            self = .snapshot(sessionID: id, bytes)
        case .resize: self = .resize(try decode(HostResize.self))
        case .setMetadata:
            let value = try decode(Metadata.self)
            self = .setMetadata(sessionID: value.sessionID, value.blob)
        case .exited: self = .exited(try decode(HostExited.self))
        case .kill:
            let value = try decode(Kill.self)
            self = .kill(sessionID: value.sessionID, signal: value.signal)
        case .close: self = .close(sessionID: try decode(SessionRef.self).sessionID)
        case .forget: self = .forget(sessionID: try decode(SessionRef.self).sessionID)
        case .heartbeat: self = .heartbeat
        case .shutdown: self = .shutdown
        case .error: self = .error(try decode(HostErrorReply.self))
        case .restoreComplete: self = .restoreComplete(claimed: try decode(Claimed.self).claimed)
        }
    }
}
