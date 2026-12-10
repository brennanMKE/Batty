// GatewayDiscovery.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayDiscovery")

/// One Bonjour browse for the whole gateway, running only while some app
/// channel asked for it. The first interest starts it; removing the last
/// cancels the task iterating it, which ends the dnssd browse. A failed browse
/// is reported and never retried here: the next interest starts it again.
///
/// Logs carry service names and pin prefixes only.
public nonisolated final class GatewayDiscovery: @unchecked Sendable {
    public typealias Browse = @Sendable () -> AsyncThrowingStream<BelfryBrowser.Event, any Error>
    /// Called with the lock held, so it must only enqueue.
    public typealias Send = @Sendable (GatewayDiscoveryEvent) -> Void

    /// dnssd's answers when Local Network access is off.
    static let policyDenied: Int32 = -65570
    static let noAuth: Int32 = -65555

    private let browse: Browse
    private let pairedPins: @Sendable () -> [String]
    private let lock = NSLock()
    private var interests: [UInt64: Send] = [:]
    private var task: Task<Void, Never>?
    /// Bumped on every start and stop, so a late event from an earlier browse is dropped.
    private var run = 0
    private var found: [String: DiscoveredServer] = [:]

    /// `pairedPins` gives the hex pins of the paired servers, to fill `matchedPins`.
    public init(browse: @escaping Browse = { BelfryBrowser.browse() }, pairedPins: @escaping @Sendable () -> [String]) {
        self.browse = browse
        self.pairedPins = pairedPins
    }

    public var isBrowsing: Bool { lock.withLock { task != nil } }

    /// `send` gets the services already found, then every change.
    public func addInterest(clientID: UInt64, send: @escaping Send) {
        lock.withLock {
            interests[clientID] = send
            let pins = pairedPins()
            for server in found.values.sorted(by: { $0.name < $1.name }) {
                send(.found(Self.wire(server, pairedPins: pins)))
            }
            guard task == nil else { return }
            run += 1
            let current = run
            let stream = browse()
            logger.info("browse started")
            task = Task { [weak self] in await self?.iterate(stream, run: current) }
        }
    }

    public func removeInterest(clientID: UInt64) {
        lock.withLock {
            guard interests.removeValue(forKey: clientID) != nil, interests.isEmpty else { return }
            stopLocked()
            logger.info("browse stopped: no one is looking")
        }
    }

    /// The Bonjour addresses of services whose TXT could be `pin`, for a call's fallback.
    public func liveAddresses(pin: KeyPin) -> [GatewayServerAddress] {
        lock.withLock {
            found.values
                .filter { $0.txt?.mayMatch(keyHash: pin.hex) ?? false }
                .sorted { $0.name < $1.name }
                .map { Self.wire($0, pairedPins: []).address }
        }
    }

    /// Call with `lock` held.
    private func stopLocked() {
        task?.cancel()
        task = nil
        run += 1
        found.removeAll()
    }

    private func iterate(_ stream: AsyncThrowingStream<BelfryBrowser.Event, any Error>, run current: Int) async {
        do {
            for try await event in stream {
                apply(event, run: current)
            }
            finish(run: current, event: .failed(reason: "The browse ended."))
        } catch {
            finish(run: current, event: Self.failure(error))
        }
    }

    private func apply(_ event: BelfryBrowser.Event, run current: Int) {
        lock.withLock {
            guard current == run else { return }
            let message: GatewayDiscoveryEvent
            switch event {
            case .found(let server):
                let id = Self.id(server)
                found[id] = server
                logger.info("found \(server.name, privacy: .public), kh \(server.txt?.keyHashPrefix.prefix(8) ?? "none", privacy: .public)")
                message = .found(Self.wire(server, pairedPins: pairedPins()))
            case .lost(let name, let domain):
                let id = GatewayDiscoveredServer.bonjourID(name: name, domain: domain)
                guard found.removeValue(forKey: id) != nil else { return }
                logger.info("lost \(name, privacy: .public)")
                message = .lost(id: id)
            }
            interests.values.forEach { $0(message) }
        }
    }

    private func finish(run current: Int, event: GatewayDiscoveryEvent) {
        lock.withLock {
            guard current == run else { return }
            logger.error("browse failed: \(String(describing: event), privacy: .public)")
            task = nil
            run += 1
            found.removeAll()
            interests.values.forEach { $0(event) }
        }
    }

    static func failure(_ error: any Error) -> GatewayDiscoveryEvent {
        if case BelfryBrowser.Error.dnsService(let code) = error {
            if code == policyDenied || code == noAuth { return .localNetworkDenied }
            return .failed(reason: "Bonjour error \(code)")
        }
        return .failed(reason: String(describing: error))
    }

    static func id(_ server: DiscoveredServer) -> String {
        switch server.source {
        case .bonjour(let name, let domain): GatewayDiscoveredServer.bonjourID(name: name, domain: domain)
        case .tailnet: GatewayDiscoveredServer.tailnetID(host: server.host)
        }
    }

    /// A Bonjour service as the app sees it; matched by its TXT key-hash prefix.
    static func wire(_ server: DiscoveredServer, pairedPins: [String]) -> GatewayDiscoveredServer {
        let source: GatewayDiscoveredServer.Source = switch server.source {
        case .bonjour(let name, let domain): .bonjour(serviceName: name, domain: domain)
        case .tailnet(let login): .tailnet(login: login)
        }
        let txt = server.txt.map {
            GatewayDiscoveredTXT(protocolMin: $0.protocolMin, protocolMax: $0.protocolMax, keyHashPrefix: $0.keyHashPrefix,
                                 variant: $0.variant?.rawValue, compatible: $0.isCompatible)
        }
        let matched = server.txt.map { txt in pairedPins.filter { txt.mayMatch(keyHash: $0) } } ?? []
        return GatewayDiscoveredServer(id: id(server), name: server.name, host: server.host, port: server.port,
                                       source: source, txt: txt, matchedPins: matched)
    }

    /// Parses the app's `tailscale status --json`. A peer matches a paired
    /// server one of whose recorded addresses has the same host: without a
    /// TXT record, Belfry's `possibleMatches` would match every server.
    public static func tailnetCandidates(statusJSON: Data, port: UInt16, servers: [GatewayPairedServer]) -> GatewayTailnetCandidates {
        let status: TailnetStatus
        do {
            status = try TailnetStatus(json: statusJSON)
        } catch TailnetStatus.ParseError.notRunning(let state) {
            return .notRunning(state: state)
        } catch {
            return .unreadable
        }
        return .candidates(status.candidates(port: port).map { candidate in
            var wired = wire(candidate, pairedPins: [])
            let host = candidate.host.lowercased()
            wired.matchedPins = servers.filter { server in
                server.addresses.contains { $0.host.lowercased() == host }
            }.map(\.pin)
            return wired
        })
    }
}
