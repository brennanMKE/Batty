// GatewayReachability.swift

import BelfryIdentity
import Foundation
import GatewayProtocol

/// Which address of each server answered last, for a short while. A call that must be sent only
/// once goes there without looking for the server again. Shared by a gateway's relays.
///
/// Wall-clock time on purpose: an answer from before the Mac slept says nothing about the network
/// it woke up on.
public nonisolated final class GatewayReachability: @unchecked Sendable {
    static let lifetime: TimeInterval = 30

    let clock: any GatewayClock
    private let lock = NSLock()
    private var answers: [String: (address: GatewayServerAddress, at: Date)] = [:]

    public init(clock: any GatewayClock) {
        self.clock = clock
    }

    func answered(_ address: GatewayServerAddress, pin: KeyPin) {
        let now = clock.now
        lock.withLock { answers[pin.hex] = (address, now) }
    }

    /// Nothing at `address` could be reached, so an earlier answer from it no longer counts.
    func failed(_ address: GatewayServerAddress, pin: KeyPin) {
        lock.withLock {
            if answers[pin.hex]?.address == address { answers[pin.hex] = nil }
        }
    }

    /// The address that answered within `lifetime`.
    func recent(pin: KeyPin) -> GatewayServerAddress? {
        let now = clock.now
        return lock.withLock {
            // A time in the future means that the clock was set back.
            guard let answer = answers[pin.hex], (0..<Self.lifetime).contains(now.timeIntervalSince(answer.at)) else { return nil }
            return answer.address
        }
    }

    /// The network changed: no earlier answer counts.
    func forgetAll() {
        lock.withLock { answers.removeAll() }
    }
}
