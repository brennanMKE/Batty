// ServerRegistry.swift

import Foundation
import Observation

/// Every server Batty tracks, app-wide: the toolbar's Servers list reads it
/// and the `server` CLI verbs write it. An entry ticks from `register` until
/// it stops or crashes, then leaves.
@MainActor
@Observable
public final class ServerRegistry {
    /// In registration order.
    public private(set) var entries: [ServerEntry] = []

    /// Called after an entry leaves the list, before it tears down.
    @ObservationIgnored public var onRemove: ((ServerEntry) -> Void)?

    @ObservationIgnored private var entryWaiters: [UUID: (predicate: (ServerEntry) -> Bool, continuation: CheckedContinuation<[ServerEntry], Never>)] = [:]

    public init() {}

    public var activeEntries: [ServerEntry] {
        entries.filter { $0.state.isRunning }
    }

    public func entry(id: UUID) -> ServerEntry? {
        entries.first { $0.id == id }
    }

    /// Only one process can listen on a loopback port, so a port names at
    /// most one entry.
    public func entry(port: UInt16) -> ServerEntry? {
        entries.first { $0.port == port }
    }

    /// The `server serve` entry serving `rootRealPath`, on either engine.
    public func entry(root rootRealPath: String) -> ServerEntry? {
        entries.first { ($0.backend as? InAppStaticServerBackend)?.root == rootRealPath || $0.served?.root == rootRealPath }
    }

    public func register(_ entry: ServerEntry) {
        guard self.entry(id: entry.id) == nil else { return }
        entry.onFinished = { [weak self] finished in self?.remove(id: finished.id) }
        entries.append(entry)
        entry.setUp(visible: true)
        noteEntriesChanged()
    }

    /// Resolves with the entries matching `predicate` the first time there
    /// is at least one: now, or on a later `register`/`noteEntriesChanged()`.
    /// Resolves with `[]` when the awaiting task is cancelled.
    public func waitForEntries(where predicate: @escaping (ServerEntry) -> Bool) async -> [ServerEntry] {
        let now = entries.filter(predicate)
        if !now.isEmpty { return now }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: [])
                } else {
                    entryWaiters[id] = (predicate, continuation)
                    resumeWaiterCountWatchers()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.entryWaiters.removeValue(forKey: id)?.continuation.resume(returning: [])
            }
        }
    }

    var pendingEntryWaiterCount: Int { entryWaiters.count }

    @ObservationIgnored private var waiterCountWatchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// Resumes once at least `count` `waitForEntries` calls are pending, so a
    /// test knows a wait is registered before it changes an entry.
    func waitForPendingEntryWaiters(_ count: Int) async {
        if entryWaiters.count >= count { return }
        await withCheckedContinuation { waiterCountWatchers.append((count, $0)) }
    }

    private func resumeWaiterCountWatchers() {
        let count = entryWaiters.count
        let ready = waiterCountWatchers.filter { $0.count <= count }
        waiterCountWatchers.removeAll { $0.count <= count }
        for watcher in ready { watcher.continuation.resume() }
    }

    /// Re-checks the `waitForEntries` waiters, after an entry's name, served
    /// folder or listener (whose command line names a shared server) is set.
    public func noteEntriesChanged() {
        for (id, waiter) in entryWaiters {
            let matches = entries.filter(waiter.predicate)
            guard !matches.isEmpty else { continue }
            entryWaiters.removeValue(forKey: id)
            waiter.continuation.resume(returning: matches)
        }
    }

    public func remove(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: index)
        entry.onFinished = nil
        onRemove?(entry)
        entry.tearDown()
    }
}
