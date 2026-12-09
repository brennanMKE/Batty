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

    public func perform(_ call: GatewayCall) async -> GatewayResult {
        guard let target = call.target else { return .success(.servers(store.servers())) }
        let pin: KeyPin
        let address: GatewayServerAddress
        switch store.resolve(target) {
        case .failure(let error):
            logger.notice("\(call.kind, privacy: .public) not sent: \(String(describing: error), privacy: .public)")
            return .failure(error)
        case .success(let resolved):
            (pin, address) = resolved
        }
        guard let baseURL = address.baseURL else { return .failure(.noAddress(pin: pin.hex)) }
        let client = makeClient(baseURL, pin, identity)
        let prefix = String(pin.hex.prefix(8))
        do {
            let reply = try await run(call, on: client)
            do {
                try store.recordSuccess(pin: pin, address: address, at: now())
            } catch {
                logger.error("couldn't record a success for \(prefix, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            logger.info("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public): ok")
            return .success(reply)
        } catch {
            let mapped = GatewayCallError(error)
            logger.notice("\(call.kind, privacy: .public) \(prefix, privacy: .public) at \(address.host, privacy: .public) failed: \(Self.summary(mapped), privacy: .public)")
            return .failure(mapped)
        }
    }

    private func run(_ call: GatewayCall, on client: any BelfryServerCalling) async throws -> GatewayReply {
        switch call {
        case .servers:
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
        }
    }

    private static func summary(_ error: GatewayCallError) -> String {
        switch error {
        case .belfry(.http(let status, _)): "http \(status)"
        case .belfry(.limit(let refusal)): "limit \(refusal.description)"
        case .belfry(let error): "\(error)"
        case .transport(let domain, let code, _): "\(domain) \(code)"
        default: "\(error)"
        }
    }
}
