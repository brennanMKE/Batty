// GatewayPairings.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayPairings")

/// The pairings the app has started, by a gateway-made handle. Each keeps its
/// `GatewayPairingSession` alive until the app confirms or cancels it, the app
/// disconnects, or a later start sweeps it once its window has been closed
/// for 15 seconds.
///
/// Logs carry the host, pin prefix and outcome only: never the code, the
/// device name or any key material.
public nonisolated final class GatewayPairings: @unchecked Sendable {
    private struct Entry {
        let clientID: UInt64
        let session: any GatewayPairingSession
        let address: GatewayServerAddress
        var confirming = false
    }

    static let sweepGrace: TimeInterval = 15

    private let startPairing: BelfryPairingStarter
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init(startPairing: @escaping BelfryPairingStarter, now: @escaping @Sendable () -> Date = Date.init) {
        self.startPairing = startPairing
        self.now = now
    }

    var count: Int { lock.withLock { entries.count } }

    public func start(_ request: GatewayPairStart, clientID: UInt64, identity: DeviceIdentity, store: PairedServerStore) async -> GatewayResult {
        sweep()
        let deviceName = request.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(deviceName.count) else { return .failure(.other("This Mac's name must be 1 to 64 characters.")) }
        let address = request.address
        guard let baseURL = address.baseURL else { return .failure(.other("\(address.host) isn't a valid host.")) }
        logger.notice("pairing started with \(address.host, privacy: .public):\(address.port, privacy: .public)")
        let session: any GatewayPairingSession
        do {
            session = try await startWithoutToken(baseURL, identity: identity, deviceName: deviceName)
        } catch {
            let mapped = GatewayCallError(error)
            logger.notice("pairing with \(address.host, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            return .failure(mapped)
        }
        let prefix = String(session.serverPin.hex.prefix(8))
        if Task.isCancelled {
            logger.notice("pairing \(prefix, privacy: .public) cancelled: the app went away")
            await session.cancel()
            return .failure(.other("cancelled"))
        }
        let handle = UUID().uuidString
        lock.withLock { entries[handle] = Entry(clientID: clientID, session: session, address: address) }
        logger.notice("pairing offered by \(prefix, privacy: .public)")
        return .success(.pairing(GatewayPairingOffer(
            handle: handle, serverName: session.serverName, serverPin: session.serverPin.hex, code: session.code,
            expiresAt: session.expiresAt, alreadyPaired: store.server(pin: session.serverPin) != nil
        )))
    }

    /// Pairing never sends a token, even to a server bound to an account: the server's key is
    /// only verified once the user compares the code, so a token sent earlier could go to anyone
    /// answering at the address. A bound server's refusal for a missing token fails the pairing.
    private func startWithoutToken(_ baseURL: URL, identity: DeviceIdentity, deviceName: String) async throws -> any GatewayPairingSession {
        do {
            return try await startPairing(baseURL, identity, deviceName)
        } catch BelfryClientError.unauthorized(let challenge) where challenge.error == nil {
            throw GatewayCallError.pairing(.boundToAccount)
        }
    }

    public func confirm(handle: String, shortName: String?, clientID: UInt64, store: PairedServerStore) async -> GatewayResult {
        let claimed: Entry? = lock.withLock {
            guard var entry = entries[handle], entry.clientID == clientID, !entry.confirming else { return nil }
            entry.confirming = true
            entries[handle] = entry
            return entry
        }
        guard let entry = claimed else { return .failure(.other("That pairing is no longer in progress.")) }
        let pin = entry.session.serverPin
        let prefix = String(pin.hex.prefix(8))
        if let shortName {
            do {
                try store.checkShortName(shortName, for: pin)
            } catch {
                // The server hasn't been told yet: the pairing stays open for another name.
                lock.withLock { entries[handle]?.confirming = false }
                logger.notice("pairing \(prefix, privacy: .public) not confirmed: \(Self.summary(error), privacy: .public)")
                return .failure(error)
            }
        }
        logger.notice("pairing \(prefix, privacy: .public) confirmed here; waiting for the server")
        let device: PairedDevice
        do {
            device = try await entry.session.confirm()
        } catch {
            drop(handle)
            let mapped = GatewayCallError(error)
            logger.notice("pairing with \(prefix, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            return .failure(mapped)
        }
        drop(handle)
        do {
            try save(device, address: entry.address, shortName: shortName, store: store)
        } catch {
            logger.error("paired \(prefix, privacy: .public) but couldn't save it: \(Self.summary(error), privacy: .public)")
            return .failure(error)
        }
        logger.notice("paired \(prefix, privacy: .public) as \(shortName ?? "(no short name)", privacy: .public)")
        guard let server = store.server(pinHex: pin.hex) else { return .failure(.notPaired(pin: pin.hex)) }
        return .success(.paired(server))
    }

    /// The server has paired this Mac by now, so a name that became taken
    /// meanwhile must not lose the pairing: it is saved without the name.
    private func save(_ device: PairedDevice, address: GatewayServerAddress, shortName: String?, store: PairedServerStore) throws(GatewayCallError) {
        do {
            try store.save(device, address: address, shortName: shortName)
        } catch .nameTaken, .invalidName {
            try store.save(device, address: address)
        }
    }

    public func cancel(handle: String, clientID: UInt64) async -> GatewayResult {
        let removed: Entry? = lock.withLock {
            guard let entry = entries[handle], entry.clientID == clientID else { return nil }
            entries[handle] = nil
            return entry
        }
        if let removed {
            logger.notice("pairing \(String(removed.session.serverPin.hex.prefix(8)), privacy: .public) cancelled")
            await removed.session.cancel()
        }
        return .success(.done)
    }

    /// The app's channel closed. Cancels on the server without waiting.
    public func cancelAll(clientID: UInt64) {
        let removed: [Entry] = lock.withLock {
            let mine = entries.filter { $0.value.clientID == clientID }
            for key in mine.keys { entries[key] = nil }
            return Array(mine.values)
        }
        guard !removed.isEmpty else { return }
        logger.notice("cancelling \(removed.count, privacy: .public) pairing(s): the app disconnected")
        for entry in removed {
            let session = entry.session
            Task { await session.cancel() }
        }
    }

    private func drop(_ handle: String) {
        lock.withLock { entries[handle] = nil }
    }

    /// Ends pairings whose window closed long enough ago that no app is waiting on them.
    private func sweep() {
        let cutoff = now()
        let stale: [Entry] = lock.withLock {
            let expired = entries.filter { !$0.value.confirming && $0.value.session.expiresAt.addingTimeInterval(Self.sweepGrace) <= cutoff }
            for key in expired.keys { entries[key] = nil }
            return Array(expired.values)
        }
        for entry in stale {
            logger.notice("pairing \(String(entry.session.serverPin.hex.prefix(8)), privacy: .public) swept: its window closed")
            let session = entry.session
            Task { await session.cancel() }
        }
    }

    static func summary(_ error: GatewayCallError) -> String {
        switch error {
        case .belfry(.http(let status, let message)): "http \(status) \(message)"
        case .belfry(let error): "\(error)"
        case .pairing(let error): "pairing \(error)"
        case .transport(let domain, let code, _): "\(domain) \(code)"
        case .nameTaken: "name taken"
        case .invalidName: "invalid name"
        default: "\(error)"
        }
    }
}
