// RemoteLocalhostResolver.swift

import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteLocalhostResolver")

nonisolated enum RemoteLocalhostResult: Equatable, Sendable {
    /// The same page at the server's tailnet address.
    case open(URL)
    /// Nothing answers at the server's tailnet address, or it isn't known.
    case notShared
    /// The port is shared, but what it points at didn't answer.
    case noAnswer
}

/// Finds where this Mac can open a localhost link from a remote terminal.
@MainActor
protocol RemoteLocalhostResolving: AnyObject {
    /// Whether the server is this Mac, so its localhost is this Mac's.
    func isThisMac(pin: String) -> Bool
    func resolve(_ link: LoopbackLink, server: RemoteServerRef) async -> RemoteLocalhostResult
}

/// Looks only: it changes nothing on the server and shares nothing.
@MainActor
final class RemoteLocalhostResolver: RemoteLocalhostResolving {
    static let shared = RemoteLocalhostResolver(
        directory: .shared, calls: GatewayClient.shared, discovery: .make(),
        probe: URLSessionHTTPProbe(followsRedirects: false), clock: SystemClock())

    /// For the name lookup and the probe together.
    static let limit: Duration = .seconds(3)
    /// What `tailscale serve` answers when the server behind it doesn't, and what a server that
    /// speaks https answers to its http.
    private static let gatewayErrors: Set<Int> = [400, 502, 503, 504]

    private let directory: RemoteServerDirectory
    private let calls: any GatewayCalling
    private let discovery: RemoteTailnetDiscovery
    private let probe: any HTTPProbing
    private let clock: any SchedulingClock
    /// Pin → the tailnet name where the server proved its key.
    private var verifiedNames: [String: String] = [:]

    init(directory: RemoteServerDirectory, calls: any GatewayCalling, discovery: RemoteTailnetDiscovery,
         probe: any HTTPProbing, clock: any SchedulingClock) {
        self.directory = directory
        self.calls = calls
        self.discovery = discovery
        self.probe = probe
        self.clock = clock
    }

    func isThisMac(pin: String) -> Bool { directory.localServerKeyHashes.contains(pin) }

    func resolve(_ link: LoopbackLink, server: RemoteServerRef) async -> RemoteLocalhostResult {
        guard link.canUseTailnet else { return .notShared }
        // Not a task group, which would wait for a gateway call that ignores cancellation.
        let (results, continuation) = AsyncStream.makeStream(of: RemoteLocalhostResult.self)
        let lookup = Task { continuation.yield(await self.find(link, pin: server.pin)) }
        let clock = clock
        let timer = Task {
            await clock.sleep(for: Self.limit)
            continuation.yield(.notShared)
        }
        defer {
            lookup.cancel()
            timer.cancel()
        }
        for await result in results { return result }
        return .notShared
    }

    private func find(_ link: LoopbackLink, pin: String) async -> RemoteLocalhostResult {
        guard let name = await verifiedName(pin: pin), !Task.isCancelled,
              let page = link.url(onTailnetHost: name),
              // The root, never the link's own path: that can hold a one-time token.
              let root = URL(string: "https://\(name):\(link.port)/") else { return .notShared }
        let answer = await probe.probe(root)
        guard !Task.isCancelled else { return .notShared }
        switch answer {
        case .answered(let status):
            logger.info("port \(link.port, privacy: .public) on \(pin.prefix(8), privacy: .public) answered \(status, privacy: .public) on the tailnet")
            return Self.gatewayErrors.contains(status) ? .noAnswer : .open(page)
        case .noResponse(let reason):
            logger.info("port \(link.port, privacy: .public) on \(pin.prefix(8), privacy: .public) isn't reachable on the tailnet: \(reason, privacy: .public)")
            verifiedNames[pin] = nil
            return .notShared
        }
    }

    /// A recorded or discovered name is only a hint; the gateway's `info` call at that one address
    /// succeeds only if the server proves its key there.
    private func verifiedName(pin: String) async -> String? {
        if let name = verifiedNames[pin] { return name }
        for address in await candidates(pin: pin) {
            guard !Task.isCancelled else { return nil }
            guard let name = Self.tailnetName(address.host) else { continue }
            do {
                guard case .info = try await calls.call(.info(GatewayServerTarget(pin: pin, address: address))) else { continue }
                verifiedNames[pin] = name
                return name
            } catch {
                logger.info("\(pin.prefix(8), privacy: .public) didn't answer at its tailnet name: \(String(describing: error), privacy: .public)")
            }
        }
        return nil
    }

    private func candidates(pin: String) async -> [GatewayServerAddress] {
        let recorded = directory.addresses[pin] ?? []
        let named = recorded.filter { Self.tailnetName($0.host) != nil }
        guard named.isEmpty, let first = recorded.first else { return named }
        guard case .candidates(let peers) = await discovery.candidates(port: first.port) else { return [] }
        return peers.compactMap { peer in
            if peer.matchedPins.contains(pin) { return GatewayServerAddress(kind: .tailnet, host: peer.host, port: first.port) }
            // `matchedPins` needs a recorded tailnet name. A server paired over Bonjour has only
            // its computer name, which the gateway matches the same way.
            let labels = [peer.name.lowercased(), Self.firstLabel(peer.host)]
            guard let local = recorded.first(where: { Self.isLocalName($0.host) && labels.contains(Self.firstLabel($0.host)) }) else { return nil }
            return GatewayServerAddress(kind: .tailnet, host: peer.host, port: local.port)
        }
    }

    /// `host` as a plain MagicDNS name, or nil if it isn't one.
    private static func tailnetName(_ host: String) -> String? {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard name.hasSuffix(".ts.net"),
              name.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x2E }) else { return nil }
        return name
    }

    private static func isLocalName(_ host: String) -> Bool {
        let host = host.lowercased()
        return host.hasSuffix(".local") || host.hasSuffix(".local.")
    }

    private static func firstLabel(_ host: String) -> String {
        String(host.lowercased().prefix { $0 != "." })
    }
}
