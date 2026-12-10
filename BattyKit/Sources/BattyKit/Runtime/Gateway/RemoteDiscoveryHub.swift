// RemoteDiscoveryHub.swift

import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteDiscoveryHub")

/// What the hub needs from the gateway connection.
nonisolated protocol RemoteDiscoveryGatewaying: Sendable {
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply
    /// Calls `handler` each time the connection comes up. Never connects.
    func observeConnected(_ handler: @escaping @Sendable () -> Void)
    func observeDiscovery(_ observer: @escaping @Sendable (GatewayDiscoveryEvent) -> Void)
}

nonisolated extension GatewayClient: RemoteDiscoveryGatewaying {}

/// What a discovery consumer subscribes to.
nonisolated protocol RemoteDiscoverySubscribing: Sendable {
    func subscribe() -> AsyncStream<GatewayDiscoveryEvent>
}

/// The app's one entry point to the gateway's Bonjour discovery. Every
/// subscribe asks the gateway to browse and the last subscriber's end tells it
/// to stop. A start while already browsing only re-sends what was found, and a
/// start after a failed browse begins a new one, so Try Again works whether
/// SwiftUI ends the old subscription before or after the new one begins. The
/// gateway drops a channel's interest with the connection, so each new
/// connection asks again while anyone is subscribed. Never connects or
/// registers the gateway itself.
nonisolated final class RemoteDiscoveryHub: RemoteDiscoverySubscribing, @unchecked Sendable {
    static let shared = RemoteDiscoveryHub(gateway: GatewayClient.shared)

    private let gateway: any RemoteDiscoveryGatewaying
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<GatewayDiscoveryEvent>.Continuation] = [:]
    private var callTail: Task<Void, Never>?

    init(gateway: any RemoteDiscoveryGatewaying) {
        self.gateway = gateway
        gateway.observeDiscovery { [weak self] event in self?.deliver(event) }
        gateway.observeConnected { [weak self] in
            guard let self else { return }
            lock.withLock {
                guard !subscribers.isEmpty else { return }
                sendLocked(.discoveryStart)
            }
        }
    }

    /// The last start or stop in flight, so tests can await it.
    var pendingCall: Task<Void, Never>? { lock.withLock { callTail } }
    var subscriberCount: Int { lock.withLock { subscribers.count } }

    func subscribe() -> AsyncStream<GatewayDiscoveryEvent> {
        let (stream, continuation) = AsyncStream<GatewayDiscoveryEvent>.makeStream()
        let id = UUID()
        lock.withLock {
            subscribers[id] = continuation
            sendLocked(.discoveryStart)
        }
        continuation.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        lock.withLock {
            guard subscribers.removeValue(forKey: id) != nil, subscribers.isEmpty else { return }
            sendLocked(.discoveryStop)
        }
    }

    private func deliver(_ event: GatewayDiscoveryEvent) {
        let targets = lock.withLock { Array(subscribers.values) }
        targets.forEach { $0.yield(event) }
    }

    /// Call with `lock` held. Calls go one at a time, in order, so a stop
    /// never overtakes the start before it.
    private func sendLocked(_ call: GatewayCall) {
        let previous = callTail
        let gateway = gateway
        callTail = Task {
            await previous?.value
            do throws(GatewayCallError) {
                _ = try await gateway.call(call)
            } catch {
                logger.info("\(call.kind, privacy: .public) not sent: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
