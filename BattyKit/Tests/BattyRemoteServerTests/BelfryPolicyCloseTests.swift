// BelfryPolicyCloseTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// What Belfry tells a device that isn't paired comes from a real `DataHub`,
/// so a Belfry that words it differently fails here.
nonisolated struct BelfryPolicyCloseTests {
    private let hub = DataHub(services: [CounterDataService()], limits: GatewayDataEndToEndTests.limits, clock: TestDataClock(), epoch: "e1")
    private let pin = KeyPin(hex: "aa11")

    private var devices: InMemoryPairedDeviceStore {
        InMemoryPairedDeviceStore([PairedDevice(pin: pin, name: "Batty", pairedAt: Date(timeIntervalSince1970: 1_800_000_000), permissions: .standard)])
    }

    /// The reason of the 1008 `connection` is closed with.
    private func policyReason(_ connection: InProcessDataConnection) async throws -> String {
        let closed = try #require(await connection.closed())
        #expect(closed.hasPrefix("1008 "))
        return String(closed.dropFirst(5))
    }

    @Test(arguments: [BelfryCloseReason.deviceUnpaired, BelfryCloseReason.ownerChanged, BelfryCloseReason.ownerRemoved, "this device is not paired"])
    func everyFinalReasonOfBelfryIsFinal(reason: String) {
        #expect(BelfryPolicyClose.isFinal(reason: reason))
    }

    @Test(arguments: [KeyPin(hex: "bb22"), nil])
    func theRefusalOfADeviceThatIsNotPairedIsFinal(pin: KeyPin?) async throws {
        let reason = try await policyReason(InProcessDataConnection(hub, pin: pin, devices: devices))
        #expect(BelfryPolicyClose.isFinal(reason: reason), "\(reason)")
    }

    @Test(arguments: [BelfryCloseReason.deviceUnpaired, "this device is not paired", "not permitted: this device is not paired"])
    func anUnpairingMeansNotPaired(reason: String) {
        #expect(BelfryPolicyClose.meansNotPaired(reason: reason))
    }

    @Test(arguments: [BelfryCloseReason.ownerChanged, BelfryCloseReason.ownerRemoved, "not permitted: this device may not create terminals", "not permitted", ""])
    func onlyAnUnpairingMeansNotPaired(reason: String) {
        #expect(!BelfryPolicyClose.meansNotPaired(reason: reason))
    }

    @Test func theServersRefusalOfAnUnknownDeviceMeansNotPaired() async throws {
        let reason = try await policyReason(InProcessDataConnection(hub, pin: KeyPin(hex: "bb22"), devices: devices))
        #expect(BelfryPolicyClose.meansNotPaired(reason: reason), "\(reason)")
    }

    /// The limit's text is Belfry 0.3.0's; later ones close the oldest connection with 1013 instead.
    @Test(arguments: ["this device already has 2 data connections", "something new", ""])
    func theConnectionLimitAndUnknownReasonsAreNot(reason: String) {
        #expect(!BelfryPolicyClose.isFinal(reason: reason))
    }
}
