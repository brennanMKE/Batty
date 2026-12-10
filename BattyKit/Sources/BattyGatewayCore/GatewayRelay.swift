// GatewayRelay.swift

import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayRelay")

/// Runs one app call against a paired server. One attempt at one address:
/// every refusal, a `409 not permitted` among them, is returned once.
///
/// Logs carry the call kind, pin prefix, host and status only: never labels,
/// request bodies, secrets or terminal output.
public nonisolated struct GatewayRelay: Sendable {
    public let identity: DeviceIdentity
    public let store: PairedServerStore
    public let makeClient: BelfryClientFactory
    public let now: @Sendable () -> Date

    public init(identity: DeviceIdentity, store: PairedServerStore, makeClient: @escaping BelfryClientFactory, now: @escaping @Sendable () -> Date = Date.init) {
        self.identity = identity
        self.store = store
        self.makeClient = makeClient
        self.now = now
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
            return .success(Resolved(client: makeClient(baseURL, pin, identity), pin: pin, address: address))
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
        case .pairStart, .pairConfirm, .pairCancel:
            return .failure(.other("pairing calls are handled by GatewayPairings"))
        case .dataRequest, .networkChanged:
            return .failure(.other("data requests and network changes are handled by the data hub"))
        default:
            break
        }
        guard let target = call.target else { return .success(.servers(store.servers())) }
        let resolved: Resolved
        switch resolve(target) {
        case .failure(let error):
            logger.notice("\(call.kind, privacy: .public) not sent: \(String(describing: error), privacy: .public)")
            return .failure(error)
        case .success(let value):
            resolved = value
        }
        let (client, pin, address) = (resolved.client, resolved.pin, resolved.address)
        let prefix = String(pin.hex.prefix(8))
        do {
            let reply = try await run(call, on: client)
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
        case .servers, .rename, .remove, .pairStart, .pairConfirm, .pairCancel, .dataRequest, .networkChanged:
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
        case .output(_, let id, let lines):
            return .output(try await client.textOutput(id, lines: lines))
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
        default: "\(error)"
        }
    }
}
