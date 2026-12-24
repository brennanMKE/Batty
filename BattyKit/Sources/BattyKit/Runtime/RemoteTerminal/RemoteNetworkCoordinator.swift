// RemoteNetworkCoordinator.swift

import BattyXPCCore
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
    /// The helper's connection came up. Called on the gateway client's queue.
    func gatewayConnected()
}

nonisolated extension RemoteNetworkFollower {
    func gatewayConnected() {}
}

/// Tells the gateway, so its data subscriptions follow the same signal. A
/// notice sent while disconnected is lost, so the coordinator re-sends its
/// current state every time the connection comes up.
nonisolated protocol RemoteNetworkGatewayNotifying: Sendable {
    func networkChanged(online: Bool) async
    /// Has the gateway learn paired servers' tailnet addresses from the
    /// Tailscale status, so a Bonjour-paired server is reachable off its LAN.
    func refreshTailnetAddresses() async
    /// Calls `handler` each time the connection comes up. Never connects.
    func observeConnected(_ handler: @escaping @Sendable () -> Void)
}

nonisolated extension GatewayClient: RemoteNetworkGatewayNotifying {
    /// Sent only while connected: `call` fails at once otherwise, and never
    /// starts the helper for this. A lost notice is re-sent on the next connect.
    func networkChanged(online: Bool) async {
        _ = try? await call(.networkChanged(online: online))
    }

    /// The candidates are ignored: the call's effect is the gateway learning
    /// the addresses. Runs nothing when Tailscale isn't installed.
    func refreshTailnetAddresses() async {
        let variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod
        _ = await RemoteTailnetDiscovery.make(calls: self).candidates(port: RemoteServerDefaults.apiPort(for: variant))
    }

    /// Once per connection: a `.status` update re-sets `.connected` and is
    /// not a new connection.
    func observeConnected(_ handler: @escaping @Sendable () -> Void) {
        let wasConnected = ConnectedFlag()
        observeStatus { status in
            let connected: Bool
            if case .connected = status { connected = true } else { connected = false }
            if wasConnected.swap(connected) == false, connected { handler() }
        }
    }
}

nonisolated private final class ConnectedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Stores `newValue` and returns what was there.
    func swap(_ newValue: Bool) -> Bool {
        lock.withLock {
            let old = value
            value = newValue
            return old
        }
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
/// follower starts the source and the last one stops it. `running` is the
/// wanted state; one thread at a time brings the source in line with it,
/// without holding the lock, so concurrent registers and unregisters always
/// leave the source running iff a follower is registered. Going offline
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
    private var tailnetRefresh: Task<Void, Never>?
    /// The run the source was last started for; nil while it is stopped.
    private var sourceRun: Int?
    private var reconciling = false
    private var reconcileAgain = false

    init(source: any RemoteNetworkEventSource, gateway: (any RemoteNetworkGatewayNotifying)? = nil, clock: any SchedulingClock = SystemClock()) {
        self.source = source
        self.gateway = gateway
        self.clock = clock
        gateway?.observeConnected { [weak self] in
            guard let self else { return }
            let toTell = lock.withLock { () -> [any RemoteNetworkFollower] in
                notifyGatewayLocked(online: online)
                return followers.values.compactMap(\.follower)
            }
            for follower in toTell { follower.gatewayConnected() }
        }
    }

    /// The settle wait in flight, so tests can await it.
    var pendingSettle: Task<Void, Never>? { lock.withLock { settleTask } }
    /// The last gateway message in flight, so tests can await it.
    var pendingGatewayNotice: Task<Void, Never>? { lock.withLock { gatewayTail } }
    /// The newest look at the tailnet, so tests can await it.
    var pendingTailnetRefresh: Task<Void, Never>? { lock.withLock { tailnetRefresh } }
    var isOnline: Bool { lock.withLock { online } }
    var isRunning: Bool { lock.withLock { running } }
    var isSourceRunning: Bool { lock.withLock { sourceRun != nil } }

    func register(_ follower: any RemoteNetworkFollower) {
        let start = lock.withLock { () -> Bool in
            followers = followers.filter { $0.value.follower != nil }
            followers[ObjectIdentifier(follower)] = Entry(follower: follower)
            guard !running else { return false }
            running = true
            run += 1
            return true
        }
        if start { reconcileSource() }
    }

    func unregister(_ follower: any RemoteNetworkFollower) {
        unregister(id: ObjectIdentifier(follower))
    }

    /// By identity, for a follower's `deinit`.
    func unregister(id: ObjectIdentifier) {
        let stopped = lock.withLock { () -> Bool in
            followers[id] = nil
            followers = followers.filter { $0.value.follower != nil }
            guard running, followers.isEmpty else { return false }
            running = false
            run += 1
            settleTask?.cancel()
            settleTask = nil
            pathSatisfied = true
            asleep = false
            // The hub would otherwise stay offline into the next run.
            if !online { notifyGatewayLocked(online: true) }
            online = true
            lastSignature = nil
            return true
        }
        if stopped { reconcileSource() }
    }

    private enum SourceOp {
        case start(run: Int, stopFirst: Bool)
        case stop
    }

    /// Brings the source in line with `running`. Only one thread drains at a
    /// time; a call that lands meanwhile (another thread, or re-entry from
    /// the source's own `start`/`stop`) marks the drainer to look again. The
    /// lock is never held while calling the source, so an event delivered
    /// synchronously from `start` cannot deadlock.
    private func reconcileSource() {
        let enter = lock.withLock { () -> Bool in
            if reconciling {
                reconcileAgain = true
                return false
            }
            reconciling = true
            return true
        }
        guard enter else { return }
        while true {
            let op = lock.withLock { () -> SourceOp? in
                reconcileAgain = false
                if running, sourceRun != run {
                    let stopFirst = sourceRun != nil
                    sourceRun = run
                    return .start(run: run, stopFirst: stopFirst)
                }
                if !running, sourceRun != nil {
                    sourceRun = nil
                    return .stop
                }
                return nil
            }
            switch op {
            case .start(let startRun, let stopFirst):
                if stopFirst { source.stop() }
                logger.notice("watching the network")
                source.start { [weak self] event in self?.handle(event, run: startRun) }
            case .stop:
                logger.notice("no longer watching the network")
                source.stop()
            case nil:
                break
            }
            let done = lock.withLock { () -> Bool in
                guard !reconcileAgain else { return false }
                reconciling = false
                return true
            }
            if done { return }
        }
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
        for follower in offline { follower.networkUnavailable() }
    }

    /// Under the lock: the followers to tell, or nil when they already know.
    private func goOfflineLocked() -> [any RemoteNetworkFollower]? {
        settleTask?.cancel()
        settleTask = nil
        guard online else { return nil }
        online = false
        notifyGatewayLocked(online: false)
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
            notifyGatewayLocked(online: true)
            return (settleTrigger, followers.values.compactMap(\.follower))
        }
        guard let (trigger, toTell) = ready else { return }
        logger.notice("network back (\(trigger.rawValue, privacy: .public)); \(toTell.count, privacy: .public) followers")
        for follower in toTell { follower.networkAvailable(trigger: trigger) }
    }

    /// Under the lock, in the same critical section that changed `online`, so
    /// notices join the queue in the order their values were decided. Only
    /// enqueues: the task runs later, waits for the one before, and takes no
    /// coordinator lock, so the gateway is never called with the lock held.
    ///
    /// The tailnet addresses are read after the notice and outside the queue:
    /// `tailscale` can take long or hang just after a wake, and until the
    /// notice arrives every view stays disconnected. A try that began without
    /// a new address finds it on its next one. Only the newest read goes on.
    private func notifyGatewayLocked(online: Bool) {
        guard let gateway else { return }
        let previous = gatewayTail
        let notice = Task {
            await previous?.value
            await gateway.networkChanged(online: online)
        }
        gatewayTail = notice
        tailnetRefresh?.cancel()
        tailnetRefresh = online ? Task {
            await notice.value
            guard !Task.isCancelled else { return }
            await gateway.refreshTailnetAddresses()
        } : nil
    }
}
