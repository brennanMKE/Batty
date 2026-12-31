// RemoteTabControlTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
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

    // MARK: - A create the server refused (#1233)

    private func offers(refused error: GatewayCallError) -> RemoteTabOffers {
        RemoteTabControl.offers(connection: .stopped(.createFailed(error)), terminalID: nil, observedSlot: nil, control: nil,
                                serverName: "gordon", gateOpen: true, canControlOnServer: true)
    }

    private static func unauthorized(_ error: String?, maxAge: Int? = nil) -> GatewayCallError {
        .belfry(.unauthorized(GatewayAuthChallenge(error: error, description: nil, maxAge: maxAge)))
    }

    private static func signInNeeded(recent: Bool) -> GatewayCallError {
        .signInRequired(GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "gordon", recent: recent, appUnavailable: false))
    }

    @Test(arguments: [unauthorized("insufficient_user_authentication", maxAge: 600), signInNeeded(recent: true)])
    func aCreateRefusedForAnOldSignInOffersSignIn(_ error: GatewayCallError) {
        #expect(offers(refused: error).remedy == .signIn)
        #expect(offers(refused: error).tryAgain)
    }

    @Test(arguments: [unauthorized(nil), unauthorized("invalid_token"), signInNeeded(recent: false)])
    func aCreateRefusedForNoSignInOffersSignIn(_ error: GatewayCallError) {
        #expect(offers(refused: error).remedy == .signIn)
        #expect(offers(refused: error).tryAgain)
    }

    @Test(arguments: [RemoteCreateWaitTests.tooMany, RemoteCreateWaitTests.atCapacity])
    func aLimitOffersNoRemedyBesideTryAgain(_ error: GatewayCallError) {
        #expect(offers(refused: error).remedy == nil)
        #expect(offers(refused: error).tryAgain)
    }

    @Test(arguments: [GatewayCallError.belfry(.http(status: 403, message: "no")), .belfry(.http(status: 400, message: "working directory not found")),
                      .notPaired(pin: "aa11"), RemoteSlotCreateFixtures.noAnswer])
    func anotherRefusalOffersNone(_ error: GatewayCallError) {
        #expect(offers(refused: error).remedy == nil)
        #expect(!offers(refused: error).tryAgain)
    }

    @Test func nothingWithTheGateClosed() {
        #expect(action(.live(.observer), gateOpen: false) == nil)
        #expect(action(.live(.controller), gateOpen: false) == nil)
    }

    @Test func observedSlotOffersStartMyOwnNotTakeControl() {
        #expect(action(.live(.observer), observedSlot: ObservedSlot(origin: .server, projectID: "p", slot: "0.0")) == nil)
    }

    @Test func takeControlHiddenOnNonOwnObserverTab() {
        let info = TerminalInfo(
            id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: "belfry attach",
            creator: .device(name: "Mac", keyHash: "k"), client: "agora")
        let control = RemoteControlInfo.of(info, myKeyHash: "k", myClient: "batty")
        #expect(control.creatorIsMine == false)
        #expect(action(.live(.observer), control: control) == nil)
        var ownInfo = info
        ownInfo.client = "batty"
        let own = RemoteControlInfo.of(ownInfo, myKeyHash: "k", myClient: "batty")
        #expect(own.creatorIsMine == true)
        #expect(action(.live(.observer), control: own) == .takeControl)
    }

    @Test func notOwnStopTextNamesDeviceOrServer() {
        #expect(RemoteTabStatusText.strip(.stopped(.notOwn(.device(name: "MacBook Pro"))), server: "gordon")
            == "Started from MacBook Pro: open it again from Remote Terminals.")
        #expect(RemoteTabStatusText.strip(.stopped(.notOwn(.server)), server: "gordon")
            == "Started on gordon: open it again from Remote Terminals.")
        #expect(RemoteStopReason.notOwn(.server).remedy(serverName: "gordon") == .none)
        #expect(!RemoteTabControl.canRetry(.stopped(.notOwn(.server))))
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
        gateOpen: Bool = true
    ) -> RemoteTabOffers {
        RemoteTabControl.offers(
            connection: connection, terminalID: terminalID, observedSlot: nil, control: control, serverName: "gordon",
            gateOpen: gateOpen, canControlOnServer: true)
    }

    @Test func releasedOffersReconnectWithoutRemedy() {
        #expect(RemoteTabControl.canRetry(.stopped(.released)))
        let offered = offers(.stopped(.released))
        #expect(offered.tryAgain)
        #expect(offered.remedy == nil)
        #expect(offered.control == nil)
        #expect(RemoteTabControl.retryTitle(.stopped(.released)) == RemoteTerminalListStrings.reconnect)
        #expect(RemoteTabControl.retryTitle(.stopped(.refused("x"))) != RemoteTerminalListStrings.reconnect)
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

    @Test func anIdentityErrorOffersOpenSettings() {
        func offers(_ connection: RemoteConnectionState) -> RemoteTabOffers {
            RemoteTabControl.offers(
                connection: connection, terminalID: "t1", observedSlot: nil, control: Self.mine, serverName: "gordon",
                gateOpen: true, canControlOnServer: true, trouble: .untrusted(RemoteTerminalBridgeTests.otherKeyError))
        }
        #expect(offers(.unreachable).tryAgain)
        #expect(offers(.unreachable).remedy == .openSettings)
        #expect(offers(.unreachable).disconnect)
        #expect(offers(.reconnecting(attempt: 1)).remedy == nil)
    }

    @Test(arguments: [RemoteHelperOutage.notRunning, .otherVersion])
    func aMissingHelperOffersSettings(_ outage: RemoteHelperOutage) {
        let offered = RemoteTabControl.offers(
            connection: .reconnecting(attempt: 3), terminalID: "t1", observedSlot: nil, control: nil, serverName: "gordon",
            gateOpen: true, canControlOnServer: true, trouble: .helperUnavailable(outage))
        #expect(offered.tryAgain)
        #expect(offered.remedy == .openSettings)
    }

    @Test func stoppedOnUnauthorizedOffersSignIn() {
        let offered = offers(.stopped(.unavailable(Self.challenge)))
        #expect(offered.tryAgain)
        #expect(offered.remedy == .signIn)
    }

    @Test(arguments: [RemoteConnectionState.connecting, .live(.controller), .live(.observer), .stopped(.gone), .ended(exitCode: 0)])
    func noTryAgainWhileConnectingLiveGoneOrEnded(state: RemoteConnectionState) {
        let offered = offers(state)
        #expect(!offered.tryAgain)
        #expect(offered.remedy == nil)
    }

    /// Restart (#1135) and Forget are never both there.
    @Test func restartTakesThePlaceOfForget() {
        func offers(_ connection: RemoteConnectionState, canRestart: Bool = true, canControl: Bool = true, gateOpen: Bool = true) -> RemoteTabOffers {
            RemoteTabControl.offers(connection: connection, terminalID: "t1", observedSlot: nil, control: Self.mine, serverName: "gordon",
                                    gateOpen: gateOpen, canControlOnServer: canControl, canRestart: canRestart)
        }
        for connection in [RemoteConnectionState.ended(exitCode: 1), .stopped(.gone)] {
            #expect(offers(connection).restart && !offers(connection).forget && !offers(connection).tryAgain)
            #expect(!offers(connection, canRestart: false).restart && !offers(connection, gateOpen: false).restart)
            #expect(!offers(connection, canControl: false).restart, "the server doesn't let this Mac start terminals")
        }
        #expect(offers(.ended(exitCode: 1), canRestart: false).forget)
        for connection in [RemoteConnectionState.live(.controller), .connecting, .reconnecting(attempt: 1), .unreachable, .stopped(.displaced), .stopped(.notPaired)] {
            #expect(!offers(connection).restart)
        }
        #expect(RemoteTerminalsMenu.tabEntries(offers(.ended(exitCode: 1)), named: "Logs").map(\.2) == ["Restart Tab: Logs"])
        #expect(offers(.ended(exitCode: 1)).restartTitle == "Restart")
        // One that never had a terminal.
        let first = offers(.stopped(.notStarted(nil)))
        #expect(first.restart && first.restartTitle == "Start" && !first.tryAgain && !first.forget && !first.disconnect && !first.end && first.control == nil)
        #expect(RemoteTerminalsMenu.tabEntries(first, named: "Logs").map(\.2) == ["Start Tab: Logs"])
        #expect(offers(.stopped(.notStarted(nil)), canRestart: false) == RemoteTabOffers() && !offers(.stopped(.notStarted(nil)), canControl: false).restart)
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

extension RemoteTabControlTests {
    static let localHint = RemoteLocalNetworkHint(host: "gordon.local", suggestsTailscale: false)
    static let parked = "gordon isn't reachable on this network. Its address, gordon.local, works only on the same local network. Batty will reconnect when the network changes or gordon is back."

    @Test func unreachableStripExplainsALocalOnlyAddress() {
        #expect(RemoteTabStatusText.strip(.unreachable, server: "gordon", hint: Self.localHint) == Self.parked)
        let tailscale = RemoteLocalNetworkHint(host: "gordon.local", suggestsTailscale: true)
        #expect(RemoteTabStatusText.strip(.unreachable, server: "gordon", hint: tailscale)
            == "\(Self.parked) If both Macs use Tailscale, pair again using its Tailscale name in Settings \u{203A} Remote Terminals.")
    }

    @Test func stoppedUnavailableStripExplainsALocalOnlyAddress() {
        let state = RemoteConnectionState.stopped(.unavailable(.transport(domain: NSURLErrorDomain, code: -1004, message: "")))
        #expect(RemoteTabStatusText.strip(state, server: "gordon", hint: Self.localHint)
            == "Can't reach gordon. Its address, gordon.local, works only on the same local network.")
    }

    @Test func stripIgnoresTheHintForOtherStates() {
        for state in [RemoteConnectionState.stopped(.gone), .reconnecting(attempt: 1), .ended(exitCode: 0)] {
            #expect(RemoteTabStatusText.strip(state, server: "gordon", hint: Self.localHint) == RemoteTabStatusText.strip(state, server: "gordon"))
        }
    }
}
