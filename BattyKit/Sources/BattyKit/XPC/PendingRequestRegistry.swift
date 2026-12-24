// PendingRequestRegistry.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PendingRequestRegistry")

/// Tracks in-flight `AppServiceProtocol.perform` reply closures so the app
/// can answer them with a distinguishable "app is terminating" response
/// before it quits (#0272 item 4), instead of letting the connection drop
/// out from under a call that is still awaiting its reply.
///
/// Without this, a CLI mid-request when the app quits sees only a raw
/// connection interruption/invalidation — indistinguishable from "the app
/// was never reachable" (`XPCExitCode.appUnavailable`, 3). Replying with
/// `XPCTerminationSignal.appTerminating` first lets the CLI report
/// `XPCExitCode.sessionTerminated` (5) instead.
///
/// Every reply block passed in here is the `@escaping @Sendable
/// (Data) -> Void` XPC hands `AppXPCService.perform`, called from
/// `Task { @MainActor ... }` after the request is decoded — this registry's
/// own methods run under `lock`, not on any particular actor, so `register`/
/// `resolve`/`terminateAll` are safe to call from `AppXPCService`'s
/// `nonisolated` context directly.
public nonisolated final class PendingRequestRegistry: @unchecked Sendable {
    private struct Entry {
        let reply: @Sendable (Data) -> Void
        let startBy: UInt64?
        var isStarted = false
        /// Ends whatever watches over a request that hasn't started.
        var stopWatching: (@Sendable () -> Void)?
    }

    private let lock = NSLock()
    private var pending: [UUID: Entry] = [:]

    public init() {}

    /// Number of requests currently awaiting a reply. Exposed for tests and
    /// for `log stream` visibility into in-flight work at shutdown time.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    /// Registers `reply` under a fresh id and returns it — the caller keeps
    /// the id to pair with a later `resolve(_:with:)`. The request must be
    /// claimed before its work, and before `startBy`.
    public func register(_ reply: @escaping @Sendable (Data) -> Void, startBy: UInt64? = nil) -> UUID {
        let id = UUID()
        lock.lock()
        pending[id] = Entry(reply: reply, startBy: startBy)
        lock.unlock()
        return id
    }

    /// Runs `stop` once the request `id` starts or is answered; at once when
    /// it already has.
    func stopWatching(_ id: UUID, with stop: @escaping @Sendable () -> Void) {
        let isWaiting = lock.withLock {
            guard pending[id]?.isStarted == false else { return false }
            pending[id]?.stopWatching = stop
            return true
        }
        if !isWaiting { stop() }
    }

    /// Marks the request started; true once, while it waits and `now` is
    /// before its `startBy`. Called right before the work. From then on the
    /// work runs to its end, so either this or `withdraw` wins, never both.
    func claim(_ id: UUID, now: UInt64) -> Bool {
        let claimed: (Bool, (@Sendable () -> Void)?) = lock.withLock {
            guard var entry = pending[id], !entry.isStarted, entry.startBy.map({ now < $0 }) ?? true else { return (false, nil) }
            let stop = entry.stopWatching
            entry.isStarted = true
            entry.stopWatching = nil
            pending[id] = entry
            return (true, stop)
        }
        claimed.1?()
        return claimed.0
    }

    /// Takes back a request that hasn't started and answers it with `data`.
    /// False when it has started, or was answered.
    @discardableResult
    func withdraw(_ id: UUID, with data: Data) -> Bool {
        let entry: Entry? = lock.withLock {
            guard pending[id]?.isStarted == false else { return nil }
            return pending.removeValue(forKey: id)
        }
        guard let entry else { return false }
        entry.stopWatching?()
        entry.reply(data)
        return true
    }

    /// Delivers `data` to the reply registered under `id`, if it is still
    /// pending, and removes it. Returns `false` (without calling `reply`)
    /// if `id` was already resolved — by a normal reply or by
    /// `terminateAll()` — which is the guard against double-invoking a
    /// reply block XPC has already delivered once.
    @discardableResult
    public func resolve(_ id: UUID, with data: Data) -> Bool {
        let entry: Entry? = lock.withLock { pending.removeValue(forKey: id) }
        guard let entry else { return false }
        entry.stopWatching?()
        entry.reply(data)
        return true
    }

    /// Answers every still-pending request with the shared
    /// `XPCTerminationSignal.appTerminating` response and clears the
    /// registry. Idempotent — a request already resolved before this runs
    /// (the normal case for a call that finished before quit) is not
    /// touched twice, since it was already removed by `resolve(_:with:)`.
    public func terminateAll() {
        let snapshot: [UUID: Entry] = {
            lock.lock()
            defer { lock.unlock() }
            let values = pending
            pending.removeAll()
            return values
        }()
        guard !snapshot.isEmpty else { return }
        logger.info("terminateAll: notifying \(snapshot.count, privacy: .public) in-flight request(s) of app termination")
        let response = XPCResponse(ok: false, error: XPCTerminationSignal.appTerminating)
        let data = (try? JSONEncoder().encode(response)) ?? Data()
        for entry in snapshot.values {
            entry.stopWatching?()
            entry.reply(data)
        }
    }
}
