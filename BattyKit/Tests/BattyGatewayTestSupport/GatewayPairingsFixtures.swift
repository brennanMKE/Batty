// GatewayPairingsFixtures.swift

@testable import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated final class NowBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A PIN pairing whose `submit` answers only when the test says so.
nonisolated final class FakePINPairingSession: GatewayPINPairingSession, @unchecked Sendable {
    let serverName: String
    let serverPin: KeyPin
    let expiresAt: Date
    let triesLeft = 3
    let pinsLeft: Int? = nil
    let submits = AsyncMailbox<String>()
    let cancels = AsyncMailbox<Void>()
    private let answers = AsyncMailbox<Result<PairedDevice, any Error>>()

    init(serverName: String = "Gordon's Mac mini", pin: String = "aa11", expiresAt: Date) {
        self.serverName = serverName
        serverPin = KeyPin(hex: pin)
        self.expiresAt = expiresAt
    }

    func answer(_ result: Result<PairedDevice, any Error>) {
        answers.put(result)
    }

    func submit(pin: String) async throws -> PairedDevice {
        submits.put(pin)
        guard let result = await answers.next() else { throw CancellationError() }
        return try result.get()
    }

    func cancel() async {
        cancels.put(())
    }
}

nonisolated final class FakePINPairingStarter: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [Result<FakePINPairingSession, any Error>] = []
    private(set) var deviceNames: [String] = []

    func enqueue(_ result: Result<FakePINPairingSession, any Error>) {
        lock.withLock { queued.append(result) }
    }

    var starter: BelfryPINPairingStarter {
        { [self] _, _, deviceName in
            let next = lock.withLock {
                deviceNames.append(deviceName)
                return queued.removeFirst()
            }
            return try next.get()
        }
    }
}

nonisolated enum GatewayPairingsFixtures {
    struct RecordedFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
