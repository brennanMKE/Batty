// GatewayRelay.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayRelay")

/// Runs one app call against a paired server. It tries the server's recorded
/// addresses (the one that worked last first), then any Bonjour or tailnet
/// address discovery has seen for its pin. Whether a failed attempt moves on to the
/// next address depends on the call (`fallback(for:)`): a read moves on after
/// any connection error, but `create`, `terminate` and `forget` move on only
/// after an error that proves the request never reached the server, so a
/// timeout or a lost connection can't run them twice. Any answer from the
/// server, a `409 not permitted` among them, ends the call and is returned once.
///
/// Logs carry the call kind, pin prefix, host and status only: never labels,
/// request bodies, secrets or terminal output.
public nonisolated struct GatewayRelay: Sendable {
    public let identity: DeviceIdentity
    public let store: PairedServerStore
    public let makeClient: BelfryClientFactory
    public let now: @Sendable () -> Date
    /// Addresses discovery sees for a pin now, tried after the recorded ones.
    public let liveAddresses: @Sendable (KeyPin) -> [GatewayServerAddress]
    /// Tokens for servers bound to an account; nil sends every request without one.
    public let broker: GatewayTokenBroker?

    public init(identity: DeviceIdentity, store: PairedServerStore, makeClient: @escaping BelfryClientFactory, now: @escaping @Sendable () -> Date = Date.init,
                liveAddresses: @escaping @Sendable (KeyPin) -> [GatewayServerAddress] = { _ in [] }, broker: GatewayTokenBroker? = nil) {
        self.identity = identity
        self.store = store
        self.makeClient = makeClient
        self.now = now
        self.liveAddresses = liveAddresses
        self.broker = broker
    }

    /// The token provider for a server whose stored details name an account; nil for one that
    /// isn't bound, or whose details were never learned.
    public func tokenProvider(pin: KeyPin) -> BelfryTokenProvider? {
        guard let broker, let server = store.server(pinHex: pin.hex), let account = server.details?.account else { return nil }
        return broker.provider(account: account, serverName: server.shortName ?? server.name)
    }

    private func client(_ baseURL: URL, _ pin: KeyPin) -> any BelfryServerCalling {
        makeClient(baseURL, pin, identity, tokenProvider(pin: pin))
    }

    /// A resolved paired server: the client to reach it and what to log and
    /// record about it.
    public struct Resolved: Sendable {
        public var client: any BelfryServerCalling
        public var pin: KeyPin
        public var address: GatewayServerAddress
    }

    /// Shared by calls and streams.
    public func resolve(_ target: GatewayServerTarget) -> Result<Resolved, GatewayCallError> {
        switch store.resolve(target) {
        case .failure(let error):
            return .failure(error)
        case .success(let (pin, address)):
            guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
            return .success(Resolved(client: client(baseURL, pin), pin: pin, address: address))
        }
    }

    /// For a reconnect loop: attempt `n` uses the `n`th address of the same
    /// list a call walks, wrapping around.
    public func resolve(_ target: GatewayServerTarget, attempt: Int) -> Result<Resolved, GatewayCallError> {
        switch addresses(for: target) {
        case .failure(let error):
            return .failure(error)
        case .success(let (pin, list)):
            let address = list[max(attempt, 0) % list.count]
            guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
            return .success(Resolved(client: client(baseURL, pin), pin: pin, address: address))
        }
    }

    /// The recorded addresses, then live ones not already among them. A
    /// target with its own address gets that address only.
    func addresses(for target: GatewayServerTarget) -> Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError> {
        store.candidates(target).map { pin, recorded in
            guard target.address == nil else { return (pin, recorded) }
            var list = recorded
            for address in liveAddresses(pin) where !list.contains(address) { list.append(address) }
            return (pin, list)
        }
    }

    /// When a failed attempt may be repeated at the next address.
    enum Fallback: Equatable {
        /// A read: repeating it at another address is harmless.
        case afterAnyTransportError
        /// Changes the server: repeat it only if the first attempt can't have
        /// reached the server, or a timeout after the server acted would run
        /// it twice (a second terminal, or a 404 for a terminate that worked).
        case onlyIfNothingWasSent
        /// Not sent to a server by `perform(_:pin:address:)`.
        case notRelayed
    }

    /// No `default:`, so a new call has to choose.
    static func fallback(for call: GatewayCall) -> Fallback {
        switch call {
        case .info, .device, .terminals, .terminalStatuses, .output, .updateDescription, .updateTags:
            .afterAnyTransportError
        case .create, .terminate, .forget:
            .onlyIfNothingWasSent
        case .servers, .rename, .remove, .setDefault, .pairStart, .pairSubmitPIN, .pairCancel, .dataRequest, .networkChanged,
             .discoveryStart, .discoveryStop, .tailnetCandidates, .signOut:
            .notRelayed
        }
    }

    /// URL loading codes raised before any request byte reached the server:
    /// the name didn't resolve, the connection was refused or unreachable, or
    /// TLS failed. `cancelled` is the pin or client-certificate rejection
    /// (`.cancelAuthenticationChallenge` in Belfry's session delegate) during
    /// the handshake; a cancelled task is ruled out separately by
    /// `Task.isCancelled`. Timeouts, lost connections and bad responses are
    /// absent on purpose: the server may already have acted.
    static let urlCodesBeforeSending: Set<Int> = [
        NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet, NSURLErrorCannotLoadFromNetwork,
        NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired,
        NSURLErrorCancelled,
    ]

    /// POSIX connect failures: no connection, so nothing was sent.
    static let posixCodesBeforeSending: Set<Int> = [Int(ECONNREFUSED), Int(EHOSTUNREACH), Int(ENETUNREACH)]

    /// The request provably never reached the server.
    static func nothingWasSent(_ error: GatewayCallError) -> Bool {
        guard case .transport(let domain, let code, _) = error else { return false }
        if domain == NSURLErrorDomain || domain == kCFErrorDomainCFNetwork as String { return urlCodesBeforeSending.contains(code) }
        if domain == NSPOSIXErrorDomain { return posixCodesBeforeSending.contains(code) }
        return false
    }

    /// Another address may answer `call` after `error`.
    static func triesNextAddress(after error: GatewayCallError, for call: GatewayCall) -> Bool {
        guard case .transport(let domain, _, _) = error, domain != GatewayCallError.belfryStreamDomain else { return false }
        switch fallback(for: call) {
        case .afterAnyTransportError: return true
        case .onlyIfNothingWasSent: return nothingWasSent(error)
        case .notRelayed: return false
        }
    }

    public func perform(_ call: GatewayCall) async -> GatewayResult {
        switch call {
        case .rename(let pinHex, let name):
            return storeOnly(call, pinHex) { () throws(GatewayCallError) in try store.rename(pin: KeyPin(hex: pinHex), to: name) }
        case .remove(let pinHex):
            return storeOnly(call, pinHex) { () throws(GatewayCallError) in
                let pin = KeyPin(hex: pinHex)
                guard store.server(pin: pin) != nil else { throw .notPaired(pin: pin.hex) }
                try store.remove(pin: pin)
            }
        case .setDefault(let pinHex):
            return storeOnly(call, pinHex ?? "") { () throws(GatewayCallError) in try store.setDefault(pin: pinHex.map { KeyPin(hex: $0) }) }
        case .pairStart, .pairSubmitPIN, .pairCancel:
            return .failure(.other("pairing calls are handled by GatewayPairings"))
        case .dataRequest, .networkChanged:
            return .failure(.other("data requests and network changes are handled by the data hub"))
        case .discoveryStart, .discoveryStop, .tailnetCandidates:
            return .failure(.other("discovery calls are handled by the gateway service"))
        case .signOut:
            return .failure(.other("sign-out is handled by the gateway service"))
        default:
            break
        }
        guard let target = call.target else { return .success(.servers(store.servers())) }
        let pin: KeyPin
        let addresses: [GatewayServerAddress]
        switch self.addresses(for: target) {
        case .failure(let error):
            logger.notice("\(call.kind, privacy: .public) not sent: \(String(describing: error), privacy: .public)")
            return .failure(error)
        case .success(let value):
            (pin, addresses) = value
        }
        for (index, address) in addresses.enumerated() {
            let result = await perform(call, pin: pin, address: address)
            guard case .failure(let error) = result, Self.triesNextAddress(after: error, for: call), !Task.isCancelled, index < addresses.count - 1 else { return result }
            logger.notice("\(call.kind, privacy: .public) \(String(pin.hex.prefix(8)), privacy: .public) at \(address.host, privacy: .public) failed: transport, trying next")
        }
        return .failure(.noAddress(pin: pin.hex))
    }

    private func perform(_ call: GatewayCall, pin: KeyPin, address: GatewayServerAddress) async -> GatewayResult {
        guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
        let token = tokenProvider(pin: pin)
        var client = makeClient(baseURL, pin, identity, token)
        let prefix = String(pin.hex.prefix(8))
        do {
            let reply: GatewayReply
            do {
                reply = try await run(call, on: client)
            } catch let error as BelfryClientError {
                guard token == nil, let learned = await learnAccount(after: error, call: call, client: client, pin: pin) else { throw error }
                logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public): the server is bound to an account; retrying with a token")
                client = makeClient(baseURL, pin, identity, learned)
                reply = try await run(call, on: client)
            }
            do {
                try store.recordSuccess(pin: pin, address: address, at: now())
            } catch {
                logger.error("couldn't record a success for \(prefix, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            if case .info(let info) = reply {
                do {
                    try store.recordInfo(info, pin: pin, at: now())
                    logger.info("info \(prefix, privacy: .public): os \(info.platform?.os.rawValue ?? "none", privacy: .public), \(info.capabilities?.count ?? 0) capabilities")
                } catch {
                    logger.error("couldn't record the info for \(prefix, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public): ok")
            return .success(reply)
        } catch {
            let mapped = GatewayCallError(error)
            logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            return .failure(mapped)
        }
    }

    /// A REST call sent without a token and refused for want of one: reads the server's
    /// `ServerInfo` on the same client, records it, and returns a provider when the server
    /// turns out to be bound. `info` itself never needs a token, so it never retries.
    private func learnAccount(after error: BelfryClientError, call: GatewayCall, client: any BelfryServerCalling, pin: KeyPin) async -> BelfryTokenProvider? {
        guard broker != nil, case .unauthorized(let challenge) = error, challenge.error == nil else { return nil }
        if case .info = call { return nil }
        guard let info = try? await client.info(), info.account != nil else { return nil }
        do {
            try store.recordInfo(info, pin: pin, at: now())
        } catch {
            logger.error("couldn't record the info for \(String(pin.hex.prefix(8)), privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
        return tokenProvider(pin: pin)
    }

    /// Fetches the server's `ServerInfo` so its details are stored. A failure is
    /// logged by `perform` and otherwise ignored.
    public func refreshInfo(pinHex: String) async {
        _ = await perform(.info(GatewayServerTarget(pin: pinHex)))
    }

    /// A call that changes only the store: no client is built.
    private func storeOnly(_ call: GatewayCall, _ pinHex: String, _ body: () throws(GatewayCallError) -> Void) -> GatewayResult {
        let prefix = String(pinHex.prefix(8))
        do {
            try body()
            logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public): ok")
            return .success(.done)
        } catch {
            logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public) failed: \(Self.summary(error), privacy: .public)")
            return .failure(error)
        }
    }

    private func run(_ call: GatewayCall, on client: any BelfryServerCalling) async throws -> GatewayReply {
        switch call {
        case .servers, .rename, .remove, .setDefault, .pairStart, .pairSubmitPIN, .pairCancel, .dataRequest, .networkChanged,
             .discoveryStart, .discoveryStop, .tailnetCandidates, .signOut:
            return .servers(store.servers())
        case .info:
            return .info(try await client.info())
        case .device:
            return .device(try await client.device())
        case .terminals(_, let labels):
            return .terminals(try await client.terminals(labels: labels))
        case .create(_, let request):
            // The creator's secrets matter only on the server's local tier; they stay here.
            let created = try await client.create(request)
            return .created(created.terminal, usage: created.usage)
        case .terminate(_, let id):
            try await client.terminate(id)
            return .done
        case .forget(_, let id):
            try await client.forget(id)
            return .done
        case .terminalStatuses(_, let ids):
            return .terminalStatuses(try await client.terminalStatuses(ids))
        case .output(_, let id, let lines):
            return .output(try await client.textOutput(id, lines: lines))
        case .updateDescription(_, let id, let description):
            return .terminalDescription(try await client.updateDescription(id, to: description))
        case .updateTags(_, let id, let add, let remove):
            return .terminalTags(try await client.updateTags(id, add: add, remove: remove))
        }
    }

    static func summary(_ error: GatewayCallError) -> String {
        switch error {
        case .belfry(.http(let status, _)): "http \(status)"
        case .belfry(.limit(let refusal)): "limit \(refusal.description)"
        case .belfry(let error): "\(error)"
        case .transport(let domain, let code, _): "\(domain) \(code)"
        case .nameTaken: "name taken"
        case .invalidName: "invalid name"
        case .signInRequired(let needed): "sign-in required (recent: \(needed.recent), app unavailable: \(needed.appUnavailable))"
        default: "\(error)"
        }
    }
}
