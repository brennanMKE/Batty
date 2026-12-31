// RemoteServerPairingModelFixtures.swift

@testable import BattyKit
import Foundation
import GatewayProtocol

/// Records every call as it arrives; a gated kind answers only when the test
/// puts its reply. The model makes its calls from main-actor Tasks, so the
/// mailboxes' hang guards wait out a backlogged main queue.
nonisolated final class GatedGatewayCalls: GatewayCalling, @unchecked Sendable {
    let received = AsyncMailbox<GatewayCall>(progressGuard: .live)
    private let lock = NSLock()
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]
    private var gates: [String: AsyncMailbox<Result<GatewayReply, GatewayCallError>>] = [:]

    func answer(_ kind: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies[kind] = result }
    }

    func gate(_ kind: String) -> AsyncMailbox<Result<GatewayReply, GatewayCallError>> {
        let gate = AsyncMailbox<Result<GatewayReply, GatewayCallError>>(progressGuard: .live)
        lock.withLock { gates[kind] = gate }
        return gate
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        received.put(call)
        let (gate, reply) = lock.withLock { (gates[call.kind], replies[call.kind]) }
        if let gate {
            guard let result = await gate.next() else { throw .gatewayUnavailable(reason: "test gate never answered") }
            return try result.get()
        }
        return try (reply ?? .success(.done)).get()
    }
}
