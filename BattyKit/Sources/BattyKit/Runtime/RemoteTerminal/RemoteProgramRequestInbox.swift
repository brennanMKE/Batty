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
    /// Belfry withdrew a claimed request that has no answer yet.
    case cancelled(key: UUID, reason: RemoteProgramRequestWithdrawal)
    /// The stream ended or lost control: whatever came on it can't be answered any more.
    case withdrawn
}

nonisolated enum RemoteProgramRequestWithdrawal: Sendable {
    /// Its caller went away. Also every reason that this Batty doesn't know.
    case byProgram
    case controlMoved
    /// The server gave up waiting. The program was told that it may have been done.
    case timedOut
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
    /// How long after `received` the bridge answers a request that has no answer yet: inside the
    /// 120 s that Belfry waits at most.
    static let answerLimit: Duration = .seconds(100)
    /// The least time left between that answer and the end of the server's `wait`.
    static let answerMargin: Duration = .seconds(10)
    /// A request whose server waits less than this gets no such answer. A verb that only tells has
    /// 10 s and is answered in the turn that claims it.
    static let minTimedWait = 30

    private enum Stage {
        case awaitingProceed(body: String)
        case ready, claimed
    }

    private struct Entry {
        let id: String
        let key: UUID
        let requester: String?
        /// Uptimes. Counted from `received`, because the server counts from there too.
        let received: Duration
        let answerBy: Duration?
        var stage: Stage
        var timer: Task<Void, Never>?
    }

    enum Expired: Equatable {
        /// The main actor has the request, so it is being asked about, looked up or performed.
        case waiting(id: String)
        /// The main actor never got to it, and now can't claim it any more.
        case unclaimed(id: String)
    }

    private var entries: [Entry] = []
    /// Ids that ended on this stream, for a late `proceed` or a repeated request.
    private var ended: [String] = []
    /// Kept across streams, so that a reconnect doesn't start the limit over.
    private var recent: [Duration] = []
    /// A request of this stream reached the main actor. One answered `waiting` is gone from here,
    /// but its question is still open there.
    private var reachedMain = false

    /// The server's `wait` can only make the time shorter.
    static func answerTime(wait: Int?) -> Duration? {
        guard let wait else { return answerLimit }
        guard wait >= minTimedWait else { return nil }
        return min(answerLimit, .seconds(wait) - answerMargin)
    }

    /// Whether the request is kept. Only then may `received` be sent.
    mutating func add(id: String, body: String, requester: String?, wait: Int?, uptime: Duration) -> Bool {
        guard !id.isEmpty, id.utf8.count <= Self.maxIDBytes, body.utf8.count <= ChannelLimits.maxBytes,
              entries.count < Self.maxOpen, !entries.contains(where: { $0.id == id }), !ended.contains(id)
        else { return false }
        recent.removeAll { uptime - $0 >= Self.rateWindow }
        guard recent.count < Self.rateLimit else { return false }
        recent.append(uptime)
        entries.append(Entry(id: id, key: UUID(), requester: requester, received: uptime,
                             answerBy: Self.answerTime(wait: wait).map { uptime + $0 }, stage: .awaitingProceed(body: body)))
        return true
    }

    /// The body, once, for a request that was received and not cancelled. `answerBy` is the uptime
    /// at which `expire` is due, if ever.
    mutating func proceed(id: String) -> (key: UUID, body: String, requester: String?, answerBy: Duration?)? {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              case .awaitingProceed(let body) = entries[index].stage else { return nil }
        entries[index].stage = .ready
        return (entries[index].key, body, entries[index].requester, entries[index].answerBy)
    }

    /// True once, for a request that is ready.
    mutating func claim(_ key: UUID) -> Bool {
        guard let index = entries.firstIndex(where: { $0.key == key }), case .ready = entries[index].stage else { return false }
        entries[index].stage = .claimed
        reachedMain = true
        return true
    }

    /// Keeps the task that will call `expire`, and cancels it when the request ends first.
    mutating func setTimer(_ timer: Task<Void, Never>, for key: UUID) {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return timer.cancel() }
        entries[index].timer = timer
    }

    /// Ends a request whose time is up and says, once, what to answer. One that Belfry hasn't said
    /// to proceed with stays: Belfry has its own limit for that.
    mutating func expire(_ key: UUID) -> Expired? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        switch entries[index].stage {
        case .awaitingProceed: return nil
        case .ready: return .unclaimed(id: remove(at: index).id)
        case .claimed: return .waiting(id: remove(at: index).id)
        }
    }

    /// Time since `received`, for a request without an answer.
    func age(of key: UUID, uptime: Duration) -> Duration? {
        entries.first { $0.key == key }.map { uptime - $0.received }
    }

    /// The key when the main actor has the request and must be told.
    mutating func cancel(id: String) -> UUID? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = remove(at: index)
        if case .claimed = entry.stage { return entry.key }
        return nil
    }

    /// Belfry's id, once, for a claimed request.
    mutating func answer(_ key: UUID) -> String? {
        guard let index = entries.firstIndex(where: { $0.key == key }), case .claimed = entries[index].stage else { return nil }
        return remove(at: index).id
    }

    /// Drops everything, on a demotion. True when the main actor must be told.
    mutating func loseControl() -> Bool {
        for entry in entries {
            entry.timer?.cancel()
            remember(entry.id)
        }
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

    private mutating func remove(at index: Int) -> Entry {
        let entry = entries.remove(at: index)
        entry.timer?.cancel()
        remember(entry.id)
        return entry
    }

    private mutating func remember(_ id: String) {
        ended.append(id)
        if ended.count > Self.rememberedIDs { ended.removeFirst(ended.count - Self.rememberedIDs) }
    }
}
