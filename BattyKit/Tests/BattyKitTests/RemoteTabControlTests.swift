// RemoteTabControlTests.swift

@testable import BattyKit
import BelfryProtocol
import GatewayProtocol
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

    private func offers(
        _ connection: RemoteConnectionState, terminalID: String? = "t1", control: RemoteControlInfo? = mine,
        gateOpen: Bool = true, signInAvailable: Bool = false
    ) -> RemoteTabOffers {
        RemoteTabControl.offers(
            connection: connection, terminalID: terminalID, observedSlot: nil, control: control, serverName: "gordon",
            gateOpen: gateOpen, canControlOnServer: true, signInAvailable: signInAvailable)
    }

    static let challenge = GatewayCallError.belfry(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil)))

    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .unreachable, .stopped(.refused("x"))])
    func offersTryAgainWhileReconnectingUnreachableOrRefused(state: RemoteConnectionState) {
        let offered = offers(state)
        #expect(offered.tryAgain)
        #expect(offered.remedy == nil)
    }

    @Test func notPairedOffersTryAgainWithOpenSettings() {
        let offered = offers(.stopped(.notPaired))
        #expect(offered.tryAgain)
        #expect(offered.remedy == .openSettings)
        #expect(offers(.stopped(.unavailable(.noAddress(pin: "aa")))).remedy == .openSettings)
    }

    @Test func signInFailureOffersTryAgainWithSignIn() {
        let offered = offers(.stopped(.unavailable(Self.challenge)), signInAvailable: true)
        #expect(offered.tryAgain)
        #expect(offered.remedy == .signIn)
        // Until Batty can sign in, the failure names no fix.
        #expect(offers(.stopped(.unavailable(Self.challenge))).remedy == nil)
    }

    @Test(arguments: [RemoteConnectionState.connecting, .live(.controller), .live(.observer), .stopped(.gone), .ended(exitCode: 0)])
    func noTryAgainWhileConnectingLiveGoneOrEnded(state: RemoteConnectionState) {
        let offered = offers(state)
        #expect(!offered.tryAgain)
        #expect(offered.remedy == nil)
    }

    @Test func forgetOnlyForAnEndedTerminalWithAnID() {
        #expect(offers(.ended(exitCode: 0)).forget)
        #expect(offers(.ended(exitCode: 0), control: nil).forget)
        #expect(!offers(.ended(exitCode: 0), terminalID: nil).forget)
        for state in [RemoteConnectionState.live(.observer), .live(.controller), .connecting, .stopped(.gone), .unreachable] {
            #expect(!offers(state).forget)
        }
    }

    @Test func forgetHiddenForAnotherDevicesTerminal() {
        var other = Self.mine
        other.creatorIsMine = false
        #expect(!offers(.ended(exitCode: 0), control: other).forget)
        other.creatorIsMine = nil
        #expect(offers(.ended(exitCode: 0), control: other).forget)
    }

    @Test(arguments: [
        RemoteConnectionState.connecting, .live(.controller), .live(.observer), .reconnecting(attempt: 2), .unreachable,
        .stopped(.gone), .stopped(.notPaired), .ended(exitCode: 1),
    ])
    func disconnectWhileConnectedOrConnecting(state: RemoteConnectionState) {
        #expect(offers(state).disconnect == state.isConnectedOrConnecting)
    }

    @Test func endOnlyWhileLiveWithAnID() {
        #expect(offers(.live(.controller)).end)
        #expect(offers(.live(.observer)).end)
        #expect(!offers(.live(.controller), terminalID: nil).end)
        for state in [RemoteConnectionState.connecting, .reconnecting(attempt: 1), .stopped(.gone), .ended(exitCode: 0)] {
            #expect(!offers(state).end)
        }
    }

    @Test(arguments: [RemoteConnectionState.stopped(.notPaired), .ended(exitCode: 0), .live(.controller), .live(.observer)])
    func nothingOffersWithTheGateClosed(state: RemoteConnectionState) {
        #expect(offers(state, gateOpen: false) == .none)
    }

    @Test func attachedClientsControllerCountsObservers() {
        #expect(RemoteAttachedClients.others(observerCount: 0, controller: "me", thisTabRole: .controller) == 0)
        #expect(RemoteAttachedClients.others(observerCount: 2, controller: "me", thisTabRole: .controller) == 2)
    }

    @Test func attachedClientsObserverExcludesItselfAndCountsController() {
        #expect(RemoteAttachedClients.others(observerCount: 1, controller: nil, thisTabRole: .observer) == 0)
        #expect(RemoteAttachedClients.others(observerCount: 1, controller: "agent", thisTabRole: .observer) == 1)
        #expect(RemoteAttachedClients.others(observerCount: 3, controller: "MacBook Pro", thisTabRole: .observer) == 3)
    }

    @Test func attachedClientsNeverNegative() {
        #expect(RemoteAttachedClients.others(observerCount: 0, controller: nil, thisTabRole: .observer) == 0)
        #expect(RemoteAttachedClients.others(observerCount: -1, controller: nil, thisTabRole: .controller) == 0)
    }
}
