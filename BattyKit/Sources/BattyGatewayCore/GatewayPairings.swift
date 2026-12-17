// GatewayPairings.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayPairings")

/// The PIN pairings the app has started, by a gateway-made handle. Each keeps
/// its session alive until the app submits the right PIN or cancels it, the
/// app disconnects, or a later start sweeps it once its window has been
/// closed for 15 seconds.
///
/// Logs carry the host, pin prefix and outcome only: never the PIN, the
/// device name or any key material.
public nonisolated final class GatewayPairings: @unchecked Sendable {
    private struct Entry {
        let clientID: UInt64
        let session: any GatewayPINPairingSession
        let address: GatewayServerAddress
        var submitting = false

        var prefix: String { String(session.serverPin.hex.prefix(8)) }
    }

    static let sweepGrace: TimeInterval = 15

    private let startPairing: BelfryPINPairingStarter
    private let now: @Sendable () -> Date
    /// Other addresses of a server just paired at an address, saved with it.
    private let otherAddresses: @Sendable (KeyPin, GatewayServerAddress) -> [GatewayServerAddress]
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init(startPairing: @escaping BelfryPINPairingStarter, now: @escaping @Sendable () -> Date = Date.init,
                otherAddresses: @escaping @Sendable (KeyPin, GatewayServerAddress) -> [GatewayServerAddress] = { _, _ in [] }) {
        self.startPairing = startPairing
        self.now = now
        self.otherAddresses = otherAddresses
    }

    var count: Int { lock.withLock { entries.count } }

    public func start(_ request: GatewayPairStart, clientID: UInt64, identity: DeviceIdentity, store: PairedServerStore) async -> GatewayResult {
        sweep()
        let deviceName = GatewayPairStart.cleanedDeviceName(request.deviceName)
        guard (1...64).contains(deviceName.count) else { return .failure(.other("This Mac's name must be 1 to 64 characters.")) }
        let address = request.address
        guard let baseURL = address.baseURL else { return .failure(.other("\(address.host) isn't a valid host.")) }
        logger.notice("pairing started with \(address.host, privacy: .public):\(address.port, privacy: .public)")
        let session: any GatewayPINPairingSession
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
            handle: handle, serverName: session.serverName, serverPin: session.serverPin.hex,
            expiresAt: session.expiresAt, alreadyPaired: store.server(pin: session.serverPin) != nil, triesLeft: session.triesLeft
        )))
    }

    /// Pairing never sends a token, even to a server bound to an account: the server's key is
    /// only verified once the PIN exchange finishes, so a token sent earlier could go to anyone
    /// answering at the address. A bound server's refusal for a missing token fails the pairing.
    private func startWithoutToken(_ baseURL: URL, identity: DeviceIdentity, deviceName: String) async throws -> any GatewayPINPairingSession {
        do {
            return try await startPairing(baseURL, identity, deviceName)
        } catch GatewayPINPairingFailure.http(status: 401, reason: Self.noTokenReason) {
            throw GatewayCallError.pairing(.boundToAccount)
        }
    }

    /// The user typed the PIN the server shows. A wrong PIN, or a new PIN after too many
    /// tries, keeps the pairing open for another submit; any other failure ends it.
    public func submitPIN(handle: String, pin: String, shortName: String?, clientID: UInt64, store: PairedServerStore) async -> GatewayResult {
        guard pin.count == 4, pin.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return .failure(.other("Enter the 4-digit PIN."))
        }
        let claimed: Entry? = lock.withLock {
            guard var entry = entries[handle], entry.clientID == clientID, !entry.submitting else { return nil }
            entry.submitting = true
            entries[handle] = entry
            return entry
        }
        guard let entry = claimed else { return .failure(.other("That pairing is no longer in progress.")) }
        let session = entry.session
        let prefix = entry.prefix
        if let shortName {
            do {
                try store.checkShortName(shortName, for: session.serverPin)
            } catch {
                lock.withLock { entries[handle]?.submitting = false }
                logger.notice("pairing \(prefix, privacy: .public) PIN not sent: \(Self.summary(error), privacy: .public)")
                return .failure(error)
            }
        }
        logger.notice("pairing \(prefix, privacy: .public) PIN sent; waiting for the server")
        let device: PairedDevice
        do {
            device = try await session.submit(pin: pin)
        } catch let failure as GatewayPINPairingFailure where Self.keepsPairingOpen(failure) {
            lock.withLock { entries[handle]?.submitting = false }
            logger.notice("pairing \(prefix, privacy: .public) stays open: \(Self.summary(GatewayCallError(failure)), privacy: .public)")
            return .failure(GatewayCallError(failure))
        } catch {
            drop(handle)
            let mapped = GatewayCallError(error)
            logger.notice("pairing with \(prefix, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            await session.cancel()
            return .failure(mapped)
        }
        drop(handle)
        return saved(device, entry: entry, shortName: shortName, store: store)
    }

    /// Belfry's reason for a 401 whose challenge names no error: the request carried no token.
    /// Belfry keeps the PIN routes open on a bound server, so only an older or stricter server sends it.
    nonisolated static let noTokenReason = "unauthorized"

    private static func keepsPairingOpen(_ failure: GatewayPINPairingFailure) -> Bool {
        switch failure {
        case .wrongPIN, .newPIN: true
        default: false
        }
    }

    private func saved(_ device: PairedDevice, entry: Entry, shortName: String?, store: PairedServerStore) -> GatewayResult {
        let pin = entry.session.serverPin
        let prefix = entry.prefix
        do {
            try save(device, address: entry.address, shortName: shortName, store: store)
        } catch {
            logger.error("paired \(prefix, privacy: .public) but couldn't save it: \(Self.summary(error), privacy: .public)")
            return .failure(error)
        }
        let others = otherAddresses(pin, entry.address)
        if !others.isEmpty {
            do throws(GatewayCallError) {
                try store.addAddresses(pin: pin, others)
                logger.notice("paired \(prefix, privacy: .public): \(others.count, privacy: .public) more addresses saved")
            } catch {
                logger.error("paired \(prefix, privacy: .public) but couldn't save its other addresses: \(Self.summary(error), privacy: .public)")
            }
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
            logger.notice("pairing \(removed.prefix, privacy: .public) cancelled")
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
            let expired = entries.filter { !$0.value.submitting && $0.value.session.expiresAt.addingTimeInterval(Self.sweepGrace) <= cutoff }
            for key in expired.keys { entries[key] = nil }
            return Array(expired.values)
        }
        for entry in stale {
            logger.notice("pairing \(entry.prefix, privacy: .public) swept: its window closed")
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
