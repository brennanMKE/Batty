// HostHandoffState.swift

import Foundation
import HostProtocol

/// The state format a helper hands to the image it execs (#0716).
public nonisolated enum HostHandoffVersion {
    /// What this build writes.
    public static let current = 1
    /// What this build can resume from.
    public static let readable: Set<Int> = [1]
}

public nonisolated struct HostHandoffState: Codable, Equatable, Sendable {
    public struct Ring: Codable, Equatable, Sendable {
        public var capacity: Int
        public var contents: Data
        public var totalWritten: UInt64

        public init(capacity: Int, contents: Data, totalWritten: UInt64) {
            self.capacity = capacity
            self.contents = contents
            self.totalWritten = totalWritten
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public var id: UUID
        public var pid: Int32
        /// -1 when the master is already closed.
        public var masterFD: Int32
        public var cols: UInt16
        public var rows: UInt16
        public var createdAt: Date
        /// `DispatchTime` uptime, which survives exec.
        public var startedUptimeNanoseconds: UInt64
        public var clientMetadata: Data?
        public var exitStatus: Int32?
        public var closing: Bool
        public var pendingInput: Data
        /// Whether the program has been sent the start of a paste. Missing
        /// from an older helper, which ignores it too.
        public var writtenPaste: BracketedPasteScanner?
        /// The client's input stream and how much of it arrived. A missing
        /// count is unknown, never 0: the client would send it all again.
        public var inputStream: UUID?
        public var inputReceived: UInt64?
        public var unclaimedDeadline: Date?
        public var ring: Ring
        public var modes: OutputModeTracker
        /// Missing from an older helper, which ignores it too.
        public var missedAlerts: MissedAlerts?

        public init(id: UUID, pid: Int32, masterFD: Int32, cols: UInt16, rows: UInt16, createdAt: Date, startedUptimeNanoseconds: UInt64, clientMetadata: Data?, exitStatus: Int32?, closing: Bool, pendingInput: Data, writtenPaste: BracketedPasteScanner? = nil, inputStream: UUID? = nil, inputReceived: UInt64? = nil, unclaimedDeadline: Date?, ring: Ring, modes: OutputModeTracker, missedAlerts: MissedAlerts? = nil) {
            self.id = id
            self.pid = pid
            self.masterFD = masterFD
            self.cols = cols
            self.rows = rows
            self.createdAt = createdAt
            self.startedUptimeNanoseconds = startedUptimeNanoseconds
            self.clientMetadata = clientMetadata
            self.exitStatus = exitStatus
            self.closing = closing
            self.pendingInput = pendingInput
            self.writtenPaste = writtenPaste
            self.inputStream = inputStream
            self.inputReceived = inputReceived
            self.unclaimedDeadline = unclaimedDeadline
            self.ring = ring
            self.modes = modes
            self.missedAlerts = missedAlerts
        }
    }

    /// A process group still being escalated: the signals left to send,
    /// the first one due at `dueAt`.
    public struct Termination: Codable, Equatable, Sendable {
        public var pgid: Int32
        public var remainingSignals: [Int32]
        public var dueAt: Date

        public init(pgid: Int32, remainingSignals: [Int32], dueAt: Date) {
            self.pgid = pgid
            self.remainingSignals = remainingSignals
            self.dueAt = dueAt
        }
    }

    public var stateVersion: Int
    public var writtenByHelperVersion: String
    public var protocolVersion: Int
    public var writtenAt: Date
    public var sessions: [Session]
    public var terminations: [Termination]

    public init(stateVersion: Int = HostHandoffVersion.current, writtenByHelperVersion: String, protocolVersion: Int, writtenAt: Date, sessions: [Session], terminations: [Termination]) {
        self.stateVersion = stateVersion
        self.writtenByHelperVersion = writtenByHelperVersion
        self.protocolVersion = protocolVersion
        self.writtenAt = writtenAt
        self.sessions = sessions
        self.terminations = terminations
    }

    /// The masters that must stay open across exec.
    public var liveMasterFDs: [Int32] {
        sessions.map(\.masterFD).filter { $0 >= 0 }
    }
}

public nonisolated struct HostHandoffSalvageEntry: Equatable, Sendable {
    public var pid: Int32
    public var masterFD: Int32

    public init(pid: Int32, masterFD: Int32) {
        self.pid = pid
        self.masterFD = masterFD
    }
}

/// The handoff file's layout, stable across state versions: magic,
/// envelope version, state version, the writer's pid, a salvage table of
/// (pid, master) pairs for every running session and every master kept
/// across exec, then the payload. Big-endian. The salvage table
/// comes first so any later build that can't read the payload can still
/// terminate and reap the shells.
public nonisolated enum HostHandoffEnvelope {
    public static let magic = Data("BTYHHOFF".utf8)
    public static let envelopeVersion: UInt32 = 1

    public enum DecodeError: Error, Equatable {
        case badMagic
        case unknownEnvelope(UInt32)
        case truncated
        case unknownStateVersion(Int)
        case foreignHelper(Int32)
        case undecodablePayload
    }

    public enum Outcome: Equatable, Sendable {
        case state(HostHandoffState)
        /// The payload can't be used. `entries` is nil when even the
        /// salvage table is unreadable.
        case salvage([HostHandoffSalvageEntry]?, reason: String)
    }

    public static func encode(_ state: HostHandoffState, helperPID: Int32) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(state)
        var data = magic
        append(&data, envelopeVersion)
        append(&data, UInt32(state.stateVersion))
        append(&data, UInt32(bitPattern: helperPID))
        // Every master that crosses exec is listed, an exited session's
        // too, so a salvaging helper's census expects all of them.
        let listed = state.sessions.filter { $0.exitStatus == nil || $0.masterFD >= 0 }
        append(&data, UInt32(listed.count))
        for session in listed {
            append(&data, UInt32(bitPattern: session.pid))
            append(&data, UInt32(bitPattern: session.masterFD))
        }
        append(&data, UInt64(payload.count))
        data.append(payload)
        return data
    }

    /// The salvage table alone; nil when the header or table is unreadable.
    public static func salvageTable(_ data: Data) -> [HostHandoffSalvageEntry]? {
        var reader = Reader(data: data)
        guard reader.take(magic.count) == magic, reader.u32() == envelopeVersion, reader.u32() != nil, reader.u32() != nil,
              let count = reader.u32(), count < 1 << 16 else { return nil }
        var entries: [HostHandoffSalvageEntry] = []
        for _ in 0..<count {
            guard let pid = reader.u32(), let fd = reader.u32() else { return nil }
            entries.append(HostHandoffSalvageEntry(pid: Int32(bitPattern: pid), masterFD: Int32(bitPattern: fd)))
        }
        return entries
    }

    public static func decode(_ data: Data, expectedHelperPID: Int32, readable: Set<Int> = HostHandoffVersion.readable) throws -> HostHandoffState {
        var reader = Reader(data: data)
        guard reader.take(magic.count) == magic else { throw DecodeError.badMagic }
        guard let envelope = reader.u32() else { throw DecodeError.truncated }
        guard envelope == envelopeVersion else { throw DecodeError.unknownEnvelope(envelope) }
        guard let version = reader.u32(), let pid = reader.u32(), let count = reader.u32() else { throw DecodeError.truncated }
        guard readable.contains(Int(version)) else { throw DecodeError.unknownStateVersion(Int(version)) }
        guard Int32(bitPattern: pid) == expectedHelperPID else { throw DecodeError.foreignHelper(Int32(bitPattern: pid)) }
        guard count < 1 << 16, reader.take(Int(count) * 8) != nil, let length = reader.u64(), length <= UInt64(Int.max),
              let payload = reader.take(Int(length)) else { throw DecodeError.truncated }
        guard let state = try? PropertyListDecoder().decode(HostHandoffState.self, from: payload), state.stateVersion == Int(version) else {
            throw DecodeError.undecodablePayload
        }
        return state
    }

    /// Decode, or say why not and what can still be salvaged.
    public static func read(_ data: Data, expectedHelperPID: Int32) -> Outcome {
        do {
            return .state(try decode(data, expectedHelperPID: expectedHelperPID))
        } catch {
            return .salvage(salvageTable(data), reason: String(describing: error))
        }
    }

    private static func append(_ data: inout Data, _ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ data: inout Data, _ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private struct Reader {
        let data: Data
        var offset = 0

        init(data: Data) {
            self.data = Data(data)
        }

        mutating func take(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            defer { offset += count }
            return data.subdata(in: offset..<offset + count)
        }

        mutating func u32() -> UInt32? {
            take(4).map { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        }

        mutating func u64() -> UInt64? {
            take(8).map { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        }
    }
}

/// What `BattyHost --handoff-versions` prints: one JSON line.
public nonisolated struct HostHandoffProbeReply: Codable, Equatable, Sendable {
    public var handoffReadable: [Int]
    public var handoffCurrent: Int
    public var protocolVersion: Int
    public var helperVersion: String

    public init(handoffReadable: [Int], handoffCurrent: Int, protocolVersion: Int, helperVersion: String) {
        self.handoffReadable = handoffReadable
        self.handoffCurrent = handoffCurrent
        self.protocolVersion = protocolVersion
        self.helperVersion = helperVersion
    }

    public func encodedLine() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The first line of `output`, or nil when it isn't a reply.
    public static func parse(_ output: Data) -> HostHandoffProbeReply? {
        let line = output.split(separator: 0x0A, omittingEmptySubsequences: true).first ?? Data()[...]
        return try? JSONDecoder().decode(HostHandoffProbeReply.self, from: Data(line))
    }

    /// The old helper execs the candidate only when it can read what the
    /// old one writes.
    public func isCompatible(current: Int = HostHandoffVersion.current) -> Bool {
        handoffReadable.contains(current)
    }
}

/// `BattyHost`'s command line.
public nonisolated enum HostLaunchArguments: Equatable, Sendable {
    case fresh
    case handoffVersions
    case resume(fd: Int32)

    public static func parse(_ arguments: [String]) -> HostLaunchArguments {
        let rest = Array(arguments.dropFirst())
        if rest == ["--handoff-versions"] { return .handoffVersions }
        if rest.count == 2, rest[0] == "--resume", let fd = Int32(rest[1]), fd > 2 { return .resume(fd: fd) }
        return .fresh
    }
}
