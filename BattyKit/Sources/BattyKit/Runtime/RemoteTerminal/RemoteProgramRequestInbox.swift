// RemoteProgramRequestInbox.swift

import BattyChannelCore
import Foundation

/// A `batty/1` request that Belfry said to proceed with, checked and on its way to the main actor.
/// Nothing acts on it before `RemoteTerminalBridge.claimProgramRequest(_:)` says yes.
nonisolated struct RemoteProgramRequest: Sendable {
    /// Made here, never the server's: a server can repeat an id.
    let key: UUID
    let message: Result<ValidatedChannelRequest, ChannelRefusal>
    /// The program's name as the server gives it: a claim.
    let requester: String?
}

nonisolated enum RemoteProgramRequestEvent: Sendable {
    case ready(RemoteProgramRequest)
    /// Belfry withdrew a claimed request. `byProgram` is false when control moved.
    case cancelled(key: UUID, byProgram: Bool)
    /// The stream ended or lost control: whatever came on it can't be answered any more.
    case withdrawn
}

/// The `batty/1` requests of one remote Tab's current stream, by Belfry's id. The bridge keeps it
/// under its lock. The server is untrusted, so every step happens at most once and in order:
/// received, told to proceed, claimed by the main actor, answered.
nonisolated struct RemoteProgramRequestInbox {
    static let maxOpen = 5
    static let maxIDBytes = 128
    static let rememberedIDs = 64
    /// Belfry allows 20 a minute, so only a server that ignores its own limit meets this one.
    static let rateLimit = 30
    static let rateWindow: Duration = .seconds(60)

    private enum Stage {
        case awaitingProceed(body: String)
        case ready, claimed
    }

    private struct Entry {
        let id: String
        let key: UUID
        let requester: String?
        var stage: Stage
    }

    private var entries: [Entry] = []
    /// Ids that ended on this stream, for a late `proceed` or a repeated request.
    private var ended: [String] = []
    /// Kept across streams, so that a reconnect doesn't start the limit over.
    private var recent: [Duration] = []
    /// A request of this stream reached the main actor. One answered `waiting` is gone from here,
    /// but its question is still open there.
    private var reachedMain = false

    /// Whether the request is kept. Only then may `received` be sent.
    mutating func add(id: String, body: String, requester: String?, uptime: Duration) -> Bool {
        guard !id.isEmpty, id.utf8.count <= Self.maxIDBytes, body.utf8.count <= ChannelLimits.maxBytes,
              entries.count < Self.maxOpen, !entries.contains(where: { $0.id == id }), !ended.contains(id)
        else { return false }
        recent.removeAll { uptime - $0 >= Self.rateWindow }
        guard recent.count < Self.rateLimit else { return false }
        recent.append(uptime)
        entries.append(Entry(id: id, key: UUID(), requester: requester, stage: .awaitingProceed(body: body)))
        return true
    }

    /// The body, once, for a request that was received and not cancelled.
    mutating func proceed(id: String) -> (key: UUID, body: String, requester: String?)? {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              case .awaitingProceed(let body) = entries[index].stage else { return nil }
        entries[index].stage = .ready
        return (entries[index].key, body, entries[index].requester)
    }

    /// True once, for a request that is ready.
    mutating func claim(_ key: UUID) -> Bool {
        guard let index = entries.firstIndex(where: { $0.key == key }), case .ready = entries[index].stage else { return false }
        entries[index].stage = .claimed
        reachedMain = true
        return true
    }

    /// The key when the main actor has the request and must be told.
    mutating func cancel(id: String) -> UUID? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = entries.remove(at: index)
        remember(id)
        if case .claimed = entry.stage { return entry.key }
        return nil
    }

    /// Belfry's id, once, for a claimed request.
    mutating func answer(_ key: UUID) -> String? {
        guard let index = entries.firstIndex(where: { $0.key == key }), case .claimed = entries[index].stage else { return nil }
        let id = entries.remove(at: index).id
        remember(id)
        return id
    }

    /// Drops everything, on a demotion. True when the main actor must be told.
    mutating func loseControl() -> Bool {
        for entry in entries { remember(entry.id) }
        entries = []
        defer { reachedMain = false }
        return reachedMain
    }

    /// Drops everything with the stream. True when the main actor must be told.
    mutating func endStream() -> Bool {
        let tellsMain = loseControl()
        ended = []
        return tellsMain
    }

    private mutating func remember(_ id: String) {
        ended.append(id)
        if ended.count > Self.rememberedIDs { ended.removeFirst(ended.count - Self.rememberedIDs) }
    }
}
