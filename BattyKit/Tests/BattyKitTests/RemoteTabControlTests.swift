// RemoteTabControlTests.swift

@testable import BattyKit
import BelfryProtocol
import Testing

nonisolated struct RemoteTabControlTests {
    static let mine = RemoteControlInfo(controllerName: "belfry attach", heldByThisMac: false, creatorIsMine: true, creatorOnlyByOther: false)

    private func action(
        _ connection: RemoteConnectionState, observedSlot: ObservedSlot? = nil, control: RemoteControlInfo? = mine,
        gateOpen: Bool = true, canControl: Bool = true
    ) -> RemoteTabControl.Action? {
        RemoteTabControl.available(connection: connection, observedSlot: observedSlot, control: control, gateOpen: gateOpen, canControlOnServer: canControl)
    }

    @Test func liveObserverOffersTakeControl() {
        #expect(action(.live(.observer)) == .takeControl)
    }

    @Test func liveControllerOffersObserveOnly() {
        #expect(action(.live(.controller)) == .observeOnly)
    }

    @Test(arguments: [RemoteConnectionState.connecting, .reconnecting(attempt: 1), .stopped(.gone), .ended(exitCode: 0)])
    func nothingWhileConnectingReconnectingStoppedOrEnded(state: RemoteConnectionState) {
        #expect(action(state) == nil)
    }

    @Test func nothingWithTheGateClosed() {
        #expect(action(.live(.observer), gateOpen: false) == nil)
        #expect(action(.live(.controller), gateOpen: false) == nil)
    }

    @Test func observedSlotOffersStartMyOwnNotTakeControl() {
        #expect(action(.live(.observer), observedSlot: ObservedSlot(origin: .server, projectID: "p", slot: "0.0")) == nil)
    }

    @Test func anotherDevicesTerminalHidesTakeControl() {
        var other = Self.mine
        other.creatorIsMine = false
        #expect(action(.live(.observer), control: other) == nil)
    }

    @Test func creatorOnlyByAnotherHidesTakeControl() {
        var other = Self.mine
        other.creatorIsMine = nil
        other.creatorOnlyByOther = true
        #expect(action(.live(.observer), control: other) == nil)
    }

    @Test func noControlPermissionHidesTakeControl() {
        #expect(action(.live(.observer), canControl: false) == nil)
        #expect(action(.live(.controller), canControl: false) == .observeOnly)
    }

    @Test func unknownCreatorStillOffersTakeControl() {
        #expect(action(.live(.observer), control: nil) == .takeControl)
        var unknown = Self.mine
        unknown.creatorIsMine = nil
        #expect(action(.live(.observer), control: unknown) == .takeControl)
    }
}
