// GatewayTokenBrokerFixtures.swift

@testable import BattyGatewayCore
import BelfryClient
import BelfryProtocol
import Foundation
import GatewayProtocol

/// Plays the app for a `GatewayTokenBroker`: counts asks and answers each with `answer`,
/// optionally after a gate opens.
nonisolated final class FakeTokenAsker: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(GatewayAccountKey, GatewayTokenNeed)] = []
    private var gate: AsyncMailbox<Bool>?
    var answer: @Sendable (AccountRequirements, GatewayTokenNeed) throws -> GatewayTokenResponse.Result
    let entered = AsyncMailbox<Int>()

    init(answer: @escaping @Sendable (AccountRequirements, GatewayTokenNeed) throws -> GatewayTokenResponse.Result) {
        self.answer = answer
    }

    var count: Int { lock.withLock { asked.count } }
    var needs: [GatewayTokenNeed] { lock.withLock { asked.map(\.1) } }

    func holdAsks() {
        lock.withLock { gate = AsyncMailbox<Bool>() }
    }

    func releaseAsks() {
        lock.withLock { gate }?.put(true)
    }

    var ask: GatewayTokenBroker.Ask {
        { [self] account, _, need in
            let (n, gate) = lock.withLock { () -> (Int, AsyncMailbox<Bool>?) in
                asked.append((GatewayAccountKey(account), need))
                return (asked.count, gate)
            }
            entered.put(n)
            if let gate { _ = await gate.next() }
            return try answer(account, need)
        }
    }
}

nonisolated enum GatewayTokenBrokerFixtures {
    static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)
}
