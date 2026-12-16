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
    public static let shared = RemoteServerDirectory(localKeyHashes: { await BelfryLocalStatus.thisMacsKeyHashes() })

    /// Sorted by short name; `name` is the short name.
    public private(set) var servers: [RemoteServerRef] = []
    /// Pins of servers known to refuse creating terminals, until the next reload.
    public private(set) var createDenied: Set<String> = []
    /// Pin → the hosts of the server's addresses, for `--server` matching by
    /// full hostname (`RemoteViewServerMatch`).
    @ObservationIgnored public private(set) var hostnames: [String: [String]] = [:]
    /// Pin → the server's own capability list (`ServerInfo.capabilities`, not filtered by this
    /// Mac's permissions), for servers whose info the gateway has learned.
    @ObservationIgnored public private(set) var capabilities: [String: [String]] = [:]

    /// Whether `servers` is a loaded list, so an empty one means no server
    /// is paired rather than not known yet. Set by `replace(with:)`, cleared
    /// by `clear()`.
    @ObservationIgnored public private(set) var hasLoaded = false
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
    /// Called when `localServerKeyHashes` changes, so homes decided before
    /// the answer are decided again.
    @ObservationIgnored var onLocalServerKeysChanged: (@MainActor () -> Void)?

    @ObservationIgnored private let calls: any GatewayCalling
    @ObservationIgnored private let awaitConnected: @Sendable () async -> GatewayClient.Status
    @ObservationIgnored private let gateOn: @MainActor () -> Bool
    @ObservationIgnored private let localHostName: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let localKeyHashes: @Sendable () async -> Set<String>
    @ObservationIgnored private let observeConnected: (@escaping @Sendable () -> Void) -> Void
    @ObservationIgnored private var observesConnections = false
    @ObservationIgnored private var isConnectionReloading = false
    /// The reload the last gateway connection started, for tests to await.
    @ObservationIgnored private(set) var connectionReload: Task<Void, Never>?

    init(
        calls: any GatewayCalling = GatewayClient.shared,
        awaitConnected: @escaping @Sendable () async -> GatewayClient.Status = { await GatewayClient.shared.awaitConnected() },
        gateOn: @escaping @MainActor () -> Bool = {
            SettingsPreference.remoteTerminalsEnabled(flags: .resolved(), defaults: .standard)
        },
        localHostName: String? = nil,
        defaults: UserDefaults = .standard,
        localKeyHashes: @escaping @Sendable () async -> Set<String> = { [] },
        observeConnected: @escaping (@escaping @Sendable () -> Void) -> Void = { handler in
            GatewayClient.shared.observeStatus { status in
                if case .connected = status { handler() }
            }
        }
    ) {
        self.observeConnected = observeConnected
        self.localKeyHashes = localKeyHashes
        self.calls = calls
        self.awaitConnected = awaitConnected
        self.gateOn = gateOn
        self.localHostName = localHostName ?? ServerShortName.thisMacName()
        self.defaults = defaults
    }

    public func reload() async {
        guard gateOn() else {
            clear()
            return
        }
        await refreshLocalServerKeys()
        guard RemoteTerminalsSettingsModel.isGatewayConnected(await awaitConnected()) else {
            logger.notice("gateway not connected; keeping \(self.servers.count, privacy: .public) servers")
            return
        }
        do {
            guard case .servers(let list) = try await calls.call(.servers) else { return }
            replace(with: list)
            setDenied([])
        } catch {
            logger.error("servers call failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The Paired Servers list in Settings pushes its result here. Mirrors the
    /// shared store's default into the app's default-server pin.
    func replace(with list: [GatewayPairedServer]) {
        RemoteCreateMemory.mirrorDefault(from: list, defaults: defaults)
        let names = ServerShortName.displayNames(for: list, localHostName: localHostName, betaPort: RemoteServerDefaults.betaAPIPort)
        let refs = list
            .map { RemoteServerRef(pin: $0.pin, name: names[$0.pin] ?? $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        hostnames = Dictionary(list.map { ($0.pin, Self.hosts(of: $0)) }, uniquingKeysWith: { first, _ in first })
        capabilities = Dictionary(list.compactMap { server in server.details?.capabilities.map { (server.pin, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        accounts = Dictionary(list.compactMap { server in server.details?.account.map { (server.pin, $0) } },
                              uniquingKeysWith: { first, _ in first })
        if servers != refs { servers = refs }
        let pins = Set(refs.map(\.pin))
        if !createDenied.isSubset(of: pins) { setDenied(createDenied.intersection(pins)) }
        hasLoaded = true
        onServersReplaced?(refs)
        onLoaded?()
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

    private func setLocalServerKeyHashes(_ hashes: Set<String>) {
        guard localServerKeyHashes != hashes else { return }
        localServerKeyHashes = hashes
        logger.notice("this Mac's Belfry key hashes: \(hashes.count, privacy: .public)")
        onLocalServerKeysChanged?()
    }

    func clear() {
        hasLoaded = false
        setLocalServerKeyHashes([])
        hostnames = [:]
        capabilities = [:]
        accounts = [:]
        if !servers.isEmpty { servers = [] }
        setDenied([])
        onCleared?()
    }

    /// The account a bound server names; nil for one that isn't bound, or not known yet.
    func account(pin: String) -> AccountRequirements? {
        accounts[pin]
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
    /// wasn't up at launch still brings the menus.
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
        for address in server.addresses + [server.lastWorkingAddress].compactMap({ $0 }) where !hosts.contains(address.host) {
            hosts.append(address.host)
        }
        return hosts
    }

    private func setDenied(_ denied: Set<String>) {
        if createDenied != denied { createDenied = denied }
    }
}
