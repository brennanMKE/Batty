// RemoteNetworkCoordinator.swift

import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteNetworkCoordinator")

/// What brought the network back.
nonisolated enum RemoteNetworkTrigger: String, Sendable, Equatable {
    case network
    case wake
}

/// A remote Tab or view that follows the network. Called without the
/// coordinator's lock held; a follower takes only its own lock.
nonisolated protocol RemoteNetworkFollower: AnyObject, Sendable {
    /// The Mac lost the network or is going to sleep: stop retrying.
    func networkUnavailable()
    /// The network is back, or changed: reconnect now what is waiting.
    func networkAvailable(trigger: RemoteNetworkTrigger)
}

/// Tells the gateway, so its data subscriptions follow the same signal.
nonisolated protocol RemoteNetworkGatewayNotifying: Sendable {
    func networkChanged(online: Bool) async
}

nonisolated extension GatewayClient: RemoteNetworkGatewayNotifying {
    /// Sent only while connected: `call` fails at once otherwise, and never
    /// starts the helper for this.
    func networkChanged(online: Bool) async {
        _ = try? await call(.networkChanged(online: online))
    }
}

/// A follower that only keeps the source running, for a remote view: the
/// gateway reconnects its data subscriptions itself.
nonisolated final class RemoteNetworkPresence: RemoteNetworkFollower {
    init() {}
    func networkUnavailable() {}
    func networkAvailable(trigger: RemoteNetworkTrigger) {}
}

/// Watches the network only while a remote Tab or view exists: the first
/// follower starts the source and the last one stops it. Going offline
/// (no path, or sleep) is reported at once; coming back is reported once
/// the path has been quiet for `settle`, so a burst of interface changes
/// reconnects once.
nonisolated final class RemoteNetworkCoordinator: @unchecked Sendable {
    static let settle: Duration = .seconds(2)

    static let shared = RemoteNetworkCoordinator(source: SystemRemoteNetworkEvents(), gateway: GatewayClient.shared)

    private struct Entry {
        weak var follower: (any RemoteNetworkFollower)?
    }

    private let source: any RemoteNetworkEventSource
    private let gateway: (any RemoteNetworkGatewayNotifying)?
    private let clock: any SchedulingClock
    private let lock = NSLock()
    private var followers: [ObjectIdentifier: Entry] = [:]
    private var running = false
    /// Bumped on every start and stop, so a late event from an earlier run
    /// is dropped.
    private var run = 0
    private var pathSatisfied = true
    private var asleep = false
    /// What followers were last told.
    private var online = true
    private var lastSignature: String?
    private var settleTask: Task<Void, Never>?
    private var settleTrigger: RemoteNetworkTrigger = .network
    private var gatewayTail: Task<Void, Never>?

    init(source: any RemoteNetworkEventSource, gateway: (any RemoteNetworkGatewayNotifying)? = nil, clock: any SchedulingClock = SystemClock()) {
        self.source = source
        self.gateway = gateway
        self.clock = clock
    }

    /// The settle wait in flight, so tests can await it.
    var pendingSettle: Task<Void, Never>? { lock.withLock { settleTask } }
    /// The last gateway message in flight, so tests can await it.
    var pendingGatewayNotice: Task<Void, Never>? { lock.withLock { gatewayTail } }
    var isOnline: Bool { lock.withLock { online } }
    var isRunning: Bool { lock.withLock { running } }

    func register(_ follower: any RemoteNetworkFollower) {
        let startRun = lock.withLock { () -> Int? in
            followers = followers.filter { $0.value.follower != nil }
            followers[ObjectIdentifier(follower)] = Entry(follower: follower)
            guard !running else { return nil }
            running = true
            run += 1
            return run
        }
        guard let startRun else { return }
        source.start { [weak self] event in self?.handle(event, run: startRun) }
    }

    func unregister(_ follower: any RemoteNetworkFollower) {
        unregister(id: ObjectIdentifier(follower))
    }

    /// By identity, for a follower's `deinit`.
    func unregister(id: ObjectIdentifier) {
        let stop = lock.withLock { () -> Bool in
            followers[id] = nil
            followers = followers.filter { $0.value.follower != nil }
            guard running, followers.isEmpty else { return false }
            running = false
            run += 1
            settleTask?.cancel()
            settleTask = nil
            pathSatisfied = true
            asleep = false
            online = true
            lastSignature = nil
            return true
        }
        if stop { source.stop() }
    }

    func handle(_ event: RemoteNetworkEvent) {
        handle(event, run: lock.withLock { run })
    }

    private func handle(_ event: RemoteNetworkEvent, run expected: Int) {
        let offline = lock.withLock { () -> [any RemoteNetworkFollower]? in
            guard running, run == expected else { return nil }
            switch event {
            case .path(let path):
                let previous = lastSignature
                lastSignature = path.signature
                pathSatisfied = path.satisfied
                guard path.satisfied else { return goOfflineLocked() }
                // The first report after starting is the path as it is, and an
                // identical one while online changes nothing.
                if online, previous == nil || previous == path.signature { return nil }
                guard !asleep else { return nil }
                scheduleSettleLocked(.network)
            case .willSleep:
                asleep = true
                return goOfflineLocked()
            case .didWake:
                asleep = false
                if pathSatisfied { scheduleSettleLocked(.wake) }
            }
            return nil
        }
        guard let offline else { return }
        logger.notice("network offline (\(event == .willSleep ? "sleep" : "path", privacy: .public)); \(offline.count, privacy: .public) followers")
        notifyGateway(online: false)
        for follower in offline { follower.networkUnavailable() }
    }

    /// Under the lock: the followers to tell, or nil when they already know.
    private func goOfflineLocked() -> [any RemoteNetworkFollower]? {
        settleTask?.cancel()
        settleTask = nil
        guard online else { return nil }
        online = false
        return followers.values.compactMap(\.follower)
    }

    private func scheduleSettleLocked(_ trigger: RemoteNetworkTrigger) {
        settleTask?.cancel()
        settleTrigger = trigger
        let clock = clock
        let expected = run
        settleTask = Task { [weak self] in
            await clock.sleep(for: Self.settle)
            guard !Task.isCancelled else { return }
            self?.settled(run: expected)
        }
    }

    private func settled(run expected: Int) {
        let ready = lock.withLock { () -> (RemoteNetworkTrigger, [any RemoteNetworkFollower])? in
            guard running, run == expected, pathSatisfied, !asleep else { return nil }
            settleTask = nil
            online = true
            return (settleTrigger, followers.values.compactMap(\.follower))
        }
        guard let (trigger, toTell) = ready else { return }
        logger.notice("network back (\(trigger.rawValue, privacy: .public)); \(toTell.count, privacy: .public) followers")
        notifyGateway(online: true)
        for follower in toTell { follower.networkAvailable(trigger: trigger) }
    }

    /// In order: each message waits for the one before.
    private func notifyGateway(online: Bool) {
        guard let gateway else { return }
        lock.withLock {
            let previous = gatewayTail
            gatewayTail = Task {
                await previous?.value
                await gateway.networkChanged(online: online)
            }
        }
    }
}
