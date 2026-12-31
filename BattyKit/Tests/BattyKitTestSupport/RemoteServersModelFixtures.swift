// RemoteServersModelFixtures.swift

import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol

/// Records calls and answers each kind from a script.
nonisolated final class FakeGatewayCalls: GatewayCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GatewayCall] = []
    private var replies: [String: Result<GatewayReply, GatewayCallError>] = [:]

    var calls: [GatewayCall] { lock.withLock { recorded } }

    func answer(_ kind: String, with result: Result<GatewayReply, GatewayCallError>) {
        lock.withLock { replies[kind] = result }
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let result = lock.withLock {
            recorded.append(call)
            return replies[call.kind] ?? .success(.done)
        }
        return try result.get()
    }
}
