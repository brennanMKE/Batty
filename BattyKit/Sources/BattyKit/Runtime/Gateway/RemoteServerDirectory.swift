// RemoteServerDirectory.swift

import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteServerDirectory")

/// The paired Belfry servers the File menu and Command Palette offer. Every
/// write happens in the methods below, called from launch, Settings actions
/// and async completions, never from a view body.
@MainActor
@Observable
public final class RemoteServerDirectory {
    /// The app's directory, the only one that asks this Mac's Belfry.
    public static let shared: RemoteServerDirectory = {
        if let own = UITestOwnBelfry(environment: ProcessInfo.processInfo.environment) {
            return RemoteServerDirectory(localKeyHashes: { [own.pin] }, runningInOwnBelfry: { key, _ in key == own.pin ? own.terminals : nil })
        }
        return RemoteServerDirectory(
            localKeyHashes: { await BelfryLocalStatus.thisMacsKeyHashes() },
            runningInOwnBelfry: { await BelfryLocalStatus.runningTerminals(serverKeyHash: $0, projectID: $1) })
    }()

    /// Sorted by short name; `name` is the short name.
    public private(set) var servers: [RemoteServerRef] = []
    /// Pins of servers known to refuse creating terminals, until one answers
    /// that this Mac may create (`noteAccess`) or is unpaired. A reload alone
    /// keeps them: clearing them would turn menu items into submenus and back
    /// until the servers refuse again.
    public private(set) var createDenied: Set<String> = []
    /// Pin → the hosts of the server's addresses, for `--server` matching by
    /// full hostname (`RemoteViewServerMatch`).
    @ObservationIgnored public private(set) var hostnames: [String: [String]] = [:]
    /// Pin → the server's recorded addresses, the last working one included.
    @ObservationIgnored private(set) var addresses: [String: [GatewayServerAddress]] = [:]
    /// Pin → the server's own capability list (`ServerInfo.capabilities`, not filtered by this
    /// Mac's permissions), for servers whose info the gateway has learned.
    @ObservationIgnored public private(set) var capabilities: [String: [String]] = [:]

    /// Whether `servers` is a loaded list, so an empty one means no server
    /// is paired rather than not known yet. Set by `replace(with:)`, cleared
    /// by `clear()`.
    @ObservationIgnored public private(set) var hasLoaded = false
    /// Why the last load failed; nil after one that worked. `hasLoaded` alone says whether an
    /// empty `servers` means that none is paired.
    @ObservationIgnored private(set) var loadProblem: RemoteServersLoadProblem?
    /// `loadProblem` once a waiting view should say it: at once if only the user can end it, else
    /// from the third failed load on. At launch the helper may just be starting.
    @ObservationIgnored private(set) var lastingLoadProblem: RemoteServersLoadProblem?
    /// Called with each `lastingLoadProblem` while no load has worked yet.
    @ObservationIgnored var onLoadFailed: (@MainActor (RemoteServersLoadProblem) -> Void)?
    /// Pin → the account a bound server names, from its stored details or the last `ServerInfo`.
    @ObservationIgnored public private(set) var accounts: [String: AccountRequirements] = [:]

    /// Called after every `replace(with:)`, so restored remote Tabs can take
    /// their server's short name.
    @ObservationIgnored var onServersReplaced: (@MainActor ([RemoteServerRef]) -> Void)?
    /// Called after every `replace(with:)`, for the Remote Terminals registry.
    @ObservationIgnored var onLoaded: (@MainActor () -> Void)?
    /// Called by `clear()`, so the registry stops with the gate.
    @ObservationIgnored var onCleared: (@MainActor () -> Void)?

    /// This Mac's own Belfry server key hashes (prod and beta), from their
    /// local status. Empty means this Mac can't tell: no Belfry here, an
    /// older one, or not asked yet.
    @ObservationIgnored public private(set) var localServerKeyHashes: Set<String> = []
    /// `localServerKeyHashes` and those of earlier answers, so that a Belfry
    /// that is only quiet isn't taken for another computer. For the approval
    /// of startup commands only; where a Project opens doesn't depend on it.
    var ownServerKeyHashes: Set<String> {
        localServerKeyHashes.union(RemoteCreateMemory.ownServerKeyHashes(defaults))
    }
    /// Called when `localServerKeyHashes` changes, so homes decided before
    /// the answer are decided again.
    @ObservationIgnored var onLocalServerKeysChanged: (@MainActor () -> Void)?

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let awaitConnected: @Sendable () async -> GatewayClient.Status
    @ObservationIgnored private let gateOn: @MainActor () -> Bool
    @ObservationIgnored private let localHostName: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let localKeyHashes: @Sendable () async -> Set<String>
    @ObservationIgnored private let runningInOwnBelfry: @Sendable (_ serverKeyHash: String, _ projectID: UUID) async -> Int?
    @ObservationIgnored private let observeConnected: (@escaping @Sendable () -> Void) -> Void
    @ObservationIgnored private var observesConnections = false
    @ObservationIgnored private var isConnectionReloading = false
    /// The reload the last gateway connection started, for tests to await.
    @ObservationIgnored private(set) var connectionReload: Task<Void, Never>?
    /// The wait before the list is asked for again, only while it hasn't loaded.
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var failedLoads = 0
    /// Resumed by `replace(with:)` and `clear()`.
    @ObservationIgnored private var loadWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(
        calls: any GatewayCalling = GatewayClient.shared,
        awaitConnected: @escaping @Sendable () async -> GatewayClient.Status = { await GatewayClient.shared.awaitConnected() },
        gateOn: @escaping @MainActor () -> Bool = {
            SettingsPreference.remoteTerminalsEnabled(flags: .resolved(), defaults: .standard)
        },
        localHostName: String? = nil,
        defaults: UserDefaults = .standard,
        clock: any SchedulingClock = SystemClock(),
        localKeyHashes: @escaping @Sendable () async -> Set<String> = { [] },
        runningInOwnBelfry: @escaping @Sendable (_ serverKeyHash: String, _ projectID: UUID) async -> Int? = { _, _ in nil },
        observeConnected: @escaping (@escaping @Sendable () -> Void) -> Void = { handler in
            GatewayClient.shared.observeStatus { status in
                if case .connected = status { handler() }
            }
        }
    ) {
        self.clock = clock
        self.observeConnected = observeConnected
        self.localKeyHashes = localKeyHashes
        self.runningInOwnBelfry = runningInOwnBelfry
        self.calls = calls
        self.awaitConnected = awaitConnected
        self.gateOn = gateOn
        self.localHostName = localHostName ?? ServerShortName.thisMacName()
        self.defaults = defaults
    }

    /// Asks the gateway for the list, connecting if needed. Until it has
    /// loaded once, a failure that can pass is tried again by itself.
    public func reload() async {
        guard gateOn() else {
            clear()
            return
        }
        cancelRetry()
        await refreshLocalServerKeys()
        // Turned off meanwhile: asking now would connect again.
        guard gateOn() else { return }
        let status = await awaitConnected()
        guard RemoteTerminalsSettingsModel.isGatewayConnected(status) else {
            logger.notice("gateway not connected; keeping \(self.servers.count, privacy: .public) servers")
            noteLoadFailed(.helper(status))
            // A failed key is pushed again by the gateway, which reloads. A
            // version mismatch lasts until Batty relaunches.
            if case .unavailable = status { scheduleRetryIfNotLoaded() }
            return
        }
        do {
            let reply = try await calls.call(.servers)
            guard gateOn() else { return }
            guard case .servers(let list) = reply else {
                noteLoadFailed(.call(.other("The helper answered with something else.")))
                return
            }
            replace(with: list)
        } catch {
            logger.error("servers call failed: \(String(describing: error), privacy: .public)")
            noteLoadFailed(.call(error))
            if case .keyUnavailable = error { return }
            scheduleRetryIfNotLoaded()
        }
    }

    private func noteLoadFailed(_ problem: RemoteServersLoadProblem) {
        guard gateOn() else { return }
        loadProblem = problem
        guard !hasLoaded, !(problem.mayPass && retriesLoad && failedLoads < Self.failedLoadsBeforeSaying) else { return }
        lastingLoadProblem = problem
        onLoadFailed?(problem)
    }

    private static let failedLoadsBeforeSaying = 2

    /// Whether the last list this Mac loaded, in this launch or an earlier one, named a server.
    var hadPairedServers: Bool { RemoteCreateMemory.hadPairedServers(defaults) == true }

    /// Not when the last list this Mac loaded was empty: nothing is paired,
    /// so nothing needs the helper.
    private var retriesLoad: Bool { RemoteCreateMemory.hadPairedServers(defaults) != false }

    private func scheduleRetryIfNotLoaded() {
        guard gateOn(), !hasLoaded, retryTask == nil, retriesLoad else { return }
        let delay = RemoteRetryPolicy.backoffDelay(attempt: failedLoads)
        failedLoads += 1
        logger.notice("paired servers not loaded; trying again in \(delay, privacy: .public) s")
        let clock = clock
        retryTask = Task { [weak self] in
            await clock.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            retryTask = nil
            guard gateOn(), !hasLoaded, !isConnectionReloading else { return }
            startConnectionReload()
        }
    }

    /// For tests: a retry just scheduled may not have reached the clock yet.
    var isRetryScheduled: Bool { retryTask != nil }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// The Paired Servers list in Settings pushes its result here. Mirrors the
    /// shared store's default into the app's default-server pin.
    func replace(with list: [GatewayPairedServer]) {
        cancelRetry()
        failedLoads = 0
        RemoteCreateMemory.mirrorDefault(from: list, defaults: defaults)
        RemoteCreateMemory.setHadPairedServers(!list.isEmpty, defaults: defaults)
        // A paired server with a key that this Mac doesn't report now may have
        // moved to another computer.
        let elsewhere = Set(list.map(\.pin)).subtracting(localServerKeyHashes)
        RemoteCreateMemory.setOwnServerKeyHashes(RemoteCreateMemory.ownServerKeyHashes(defaults).subtracting(elsewhere), defaults: defaults)
        let names = ServerShortName.displayNames(for: list, localHostName: localHostName, betaPort: RemoteServerDefaults.betaAPIPort)
        let refs = list
            .map { RemoteServerRef(pin: $0.pin, name: names[$0.pin] ?? $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        addresses = Dictionary(list.map { ($0.pin, Self.addresses(of: $0)) }, uniquingKeysWith: { first, _ in first })
        hostnames = Dictionary(list.map { ($0.pin, Self.hosts(of: $0)) }, uniquingKeysWith: { first, _ in first })
        capabilities = Dictionary(list.compactMap { server in server.details?.capabilities.map { (server.pin, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        accounts = Dictionary(list.compactMap { server in server.details?.account.map { (server.pin, $0) } },
                              uniquingKeysWith: { first, _ in first })
        if servers != refs { servers = refs }
        let pins = Set(refs.map(\.pin))
        if !createDenied.isSubset(of: pins) { setDenied(createDenied.intersection(pins)) }
        hasLoaded = true
        loadProblem = nil
        lastingLoadProblem = nil
        onServersReplaced?(refs)
        onLoaded?()
        resumeLoadWaiters()
    }

    /// Returns once the servers are loaded, `clear()` ran, or `limit` passed,
    /// whichever comes first. Starts a load unless one is running.
    func waitUntilLoaded(atMost limit: Duration, clock: any SchedulingClock) async {
        guard !hasLoaded, gateOn() else { return }
        if !isConnectionReloading { startConnectionReload() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.loadedOrCleared() }
            group.addTask { await clock.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }

    private func loadedOrCleared() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if hasLoaded || !gateOn() || Task.isCancelled {
                    continuation.resume()
                } else {
                    loadWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.loadWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    private func resumeLoadWaiters() {
        let waiters = loadWaiters.values
        loadWaiters = [:]
        waiters.forEach { $0.resume() }
    }

    /// Asks this Mac's Belfry servers for their key hashes; only with the
    /// gate open.
    func refreshLocalServerKeys() async {
        guard gateOn() else {
            setLocalServerKeyHashes([])
            return
        }
        let hashes = await localKeyHashes()
        guard gateOn() else { return }
        setLocalServerKeyHashes(hashes)
    }

    /// How many terminals of the Project run in this Mac's own Belfry with
    /// that key; only with the gate open. Nil when it doesn't say, or not
    /// within `limit`: the question may go on, but nobody waits for it.
    func runningTerminals(ofProject projectID: UUID, serverKeyHash: String, atMost limit: Duration, clock: any SchedulingClock) async -> Int? {
        guard gateOn() else { return nil }
        let question = runningInOwnBelfry
        return await Self.answer(within: limit, clock: clock) { await question(serverKeyHash, projectID) }
    }

    /// `refreshLocalServerKeys()`, but nobody waits longer than `limit`: an
    /// answer that comes later is still taken.
    func refreshLocalServerKeys(atMost limit: Duration, clock: any SchedulingClock) async {
        guard gateOn() else { return }
        _ = await Self.answer(within: limit, clock: clock) { [weak self] in await self?.refreshLocalServerKeys() }
    }

    /// The answer to `question`, or nil after `limit`. The question may go on,
    /// but nobody waits for it.
    static func answer<Value: Sendable>(
        within limit: Duration, clock: any SchedulingClock, to question: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        let (answers, answer) = AsyncStream<Value?>.makeStream()
        Task { answer.yield(await question()) }
        let timeLimit = Task {
            await clock.sleep(for: limit)
            answer.yield(nil)
        }
        defer { timeLimit.cancel() }
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() ?? nil
    }

    private func setLocalServerKeyHashes(_ hashes: Set<String>) {
        if !hashes.isEmpty {
            RemoteCreateMemory.setOwnServerKeyHashes(RemoteCreateMemory.ownServerKeyHashes(defaults).union(hashes), defaults: defaults)
        }
        guard localServerKeyHashes != hashes else { return }
        localServerKeyHashes = hashes
        logger.notice("this Mac's Belfry key hashes: \(hashes.count, privacy: .public)")
        onLocalServerKeysChanged?()
    }

    func clear() {
        cancelRetry()
        failedLoads = 0
        hasLoaded = false
        loadProblem = nil
        lastingLoadProblem = nil
        setLocalServerKeyHashes([])
        hostnames = [:]
        addresses = [:]
        capabilities = [:]
        accounts = [:]
        if !servers.isEmpty { servers = [] }
        setDenied([])
        onCleared?()
        resumeLoadWaiters()
    }

    /// The account a bound server names; nil for one that isn't bound, or not known yet.
    func account(pin: String) -> AccountRequirements? {
        accounts[pin]
    }

    /// What the server just said in its details; nil when it isn't bound any more.
    func noteAccount(pin: String, _ account: AccountRequirements?) {
        accounts[pin] = account
    }

    /// What the server just said of itself; it can be newer than the list of paired servers.
    func noteInfo(pin: String, _ info: ServerInfo) {
        guard servers.contains(where: { $0.pin == pin }), let offered = info.capabilities else { return }
        capabilities[pin] = offered
    }

    func noteAccess(pin: String, access: RemoteServerAccess) {
        if let account = access.account { accounts[pin] = account }
        var denied = createDenied
        if access.deviceKeyHash != nil, !access.offeredActions.contains(.create) {
            denied.insert(pin)
        } else if access.offeredActions.contains(.create) {
            denied.remove(pin)
        }
        setDenied(denied)
    }

    func noteCreateRefused(pin: String) {
        setDenied(createDenied.union([pin]))
    }

    /// At launch: only for a user who already opted in. Never registers.
    /// Also reloads each time the gateway connects later, so a gateway that
    /// wasn't up at launch still brings the menus, whoever connects it.
    public func connectIfEnabled() {
        guard gateOn() else { return }
        startConnectionReload()
        guard !observesConnections else { return }
        observesConnections = true
        observeConnected { [weak self] in
            Task { @MainActor in self?.noteGatewayConnected() }
        }
    }

    /// A reload already waiting for the connection covers this one.
    func noteGatewayConnected() {
        guard gateOn(), !isConnectionReloading else { return }
        startConnectionReload()
    }

    private func startConnectionReload() {
        isConnectionReloading = true
        connectionReload = Task { [weak self] in
            await self?.reload()
            self?.isConnectionReloading = false
        }
    }

    private static func hosts(of server: GatewayPairedServer) -> [String] {
        var hosts: [String] = []
        for address in addresses(of: server) where !hosts.contains(address.host) {
            hosts.append(address.host)
        }
        return hosts
    }

    private static func addresses(of server: GatewayPairedServer) -> [GatewayServerAddress] {
        guard let last = server.lastWorkingAddress, !server.addresses.contains(last) else { return server.addresses }
        return server.addresses + [last]
    }

    private func setDenied(_ denied: Set<String>) {
        if createDenied != denied { createDenied = denied }
    }
}
