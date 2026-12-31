// RemoteTerminalBridgeNetworkTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

// MARK: - Network changes, 1013 and reconnect roles (#0846)

nonisolated extension RemoteTerminalBridgeTests {
    static let restarting = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.tryAgainLater, message: "server restarting"))
    static let detached = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.detached, message: BelfryCloseReason.detached))
    static let displaced = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.displaced, message: BelfryCloseReason.displaced))

    /// A live controller whose server lists `list` and offers `capabilities`.
    static func liveController(listing list: [TerminalInfo] = [RemoteTerminalBridgeFixtures.info()], capabilities: [String]? = nil, controls: RemoteControlRegistry? = nil) async throws -> (RemoteTerminalBridgeFixtures.Harness, FakeRemoteChannel.Open) {
        let harness = RemoteTerminalBridgeFixtures.Harness(controls: controls)
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving(list, capabilities: capabilities))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        return (harness, open)
    }

    @Test func offlineWhileReconnectingParksWithoutABackoffTick() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.networkUnavailable()
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(await harness.clock.advance(by: .seconds(60)) == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func dropWhileOfflineParksAsUnreachable() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        open.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func networkBackReconnectsAParkedTabAtOnce() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 0))
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(harness.clock.pendingCount == 0)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func networkBackSkipsTheRemainingBackoffWait() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.networkAvailable(trigger: .wake)
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func failureRightAfterNetworkBackParksAsUnreachable() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        let second = try await harness.nextOpen()
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    /// The helper found the server at another address: the next try goes there.
    @Test func afterANetworkChangeAnAnsweredLookupRetries() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        let second = try await harness.nextOpen()
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: RemoteTerminalBridgeFixtures.info()))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let third = try await harness.nextOpen()
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func backoffReachingTheCapParksAsUnreachable() async throws {
        let (harness, first) = try await Self.liveController()
        var open = first
        for (index, delay) in RemoteTerminalBridge.backoff.dropLast().enumerated() {
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay) == 1)
            open = try await harness.nextOpen()
        }
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    // MARK: - A server that can't be trusted, or doesn't trust this Mac (#1227)

    /// What Belfry's client makes of a server with another key.
    static let otherKeyError = GatewayCallError.transport(domain: NSURLErrorDomain, code: -999, message: "cancelled")
    static let otherKey = GatewayStreamEnded.Reason.failed(otherKeyError)

    static func policyClose(_ reason: String) -> GatewayStreamEnded.Reason {
        .failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: reason))
    }

    /// A Tab that gave up because every try since the network came back failed the server's identity.
    static func parkedUntrusted(_ error: GatewayCallError = otherKeyError) async throws -> RemoteTerminalBridgeFixtures.Harness {
        let otherKey = GatewayStreamEnded.Reason.failed(error)
        let (harness, first) = try await liveController()
        harness.bridge.networkUnavailable()
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        var open = try await harness.nextOpen()
        for (index, delay) in RemoteTerminalBridge.backoff.dropLast().enumerated() {
            open.events(.ended(otherKey, terminal: nil))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(harness.bridge.snapshot.trouble == nil)
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay) == 1)
            open = try await harness.nextOpen()
        }
        open.events(.ended(otherKey, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.bridge.snapshot.trouble == .untrusted(error))
        return harness
    }

    /// Not at once after a network change either: a sign-in page fails the same way.
    @Test func aTabWithAnIdentityErrorSaysSoWhenItParks() async throws {
        let harness = try await Self.parkedUntrusted()
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    /// Passing a sign-in page changes no network.
    @Test func aTabWithAnIdentityErrorComesBackByItself() async throws {
        let harness = try await Self.parkedUntrusted()
        for _ in 1...2 {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: .seconds(30)) == 1)
            let open = try await harness.nextOpen()
            #expect(harness.bridge.snapshot.connection == .unreachable)
            open.events(.ended(Self.otherKey, terminal: nil))
            #expect(harness.bridge.snapshot.trouble == .untrusted(Self.otherKeyError))
        }
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(30)) == 1)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.trouble == nil)
        #expect(harness.clock.pendingCount == 0)
    }

    // The server refuses this Mac's certificate: unpaired while Batty was closed (#1290).

    @Test func aRefusedDeviceSaysSoWhenItParks() async throws {
        let harness = try await Self.parkedUntrusted(GatewayCallCodingFixtures.deviceRefused())
        #expect(RemoteTabStatusText.strip(.unreachable, server: "gordon", trouble: harness.bridge.snapshot.trouble) == "This Mac isn't paired with gordon.")
        #expect(harness.bridge.persistedRecord?.terminalID == "t1")
    }

    /// Nobody has to press Try Again after pairing again.
    @Test func aRefusedDeviceComesBackAfterPairingAgain() async throws {
        let harness = try await Self.parkedUntrusted(GatewayCallCodingFixtures.deviceRefused())
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(30)) == 1)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.trouble == nil)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func oneRefusalOnlyReconnects() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(.failed(GatewayCallCodingFixtures.deviceRefused()), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(harness.bridge.snapshot.trouble == nil)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func closingATabWithAnIdentityErrorEndsItsTries() async throws {
        let harness = try await Self.parkedUntrusted()
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.close()
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func aTabWithAnIdentityErrorTriesAgainWhenTheNetworkChanges() async throws {
        let harness = try await Self.parkedUntrusted()
        #expect(harness.bridge.snapshot.trouble == .untrusted(Self.otherKeyError))
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.trouble == nil)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.trouble == nil)
    }

    @Test func offlineAfterAnIdentityErrorIsUnreachable() async throws {
        let parked = try await Self.parkedUntrusted()
        #expect(await parked.clock.waitForSleepers(1))
        parked.bridge.networkUnavailable()
        #expect(parked.clock.pendingCount == 0)
        #expect(parked.bridge.snapshot.connection == .unreachable)
        #expect(parked.bridge.snapshot.trouble == nil)

        let trying = try await Self.parkedUntrusted()
        trying.bridge.retryNow()
        trying.bridge.networkUnavailable()
        #expect(trying.bridge.snapshot.connection == .unreachable)
        #expect(trying.bridge.snapshot.trouble == nil)
    }

    /// A lost connection may be the network's fault, so it is never called a missing pairing.
    @Test func anotherErrorAfterItClearsTheReason() async throws {
        let harness = try await Self.parkedUntrusted()
        harness.bridge.networkAvailable(trigger: .network)
        try await harness.nextOpen().events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.bridge.snapshot.trouble == nil)
    }

    @Test func aProjectTabsLookupSaysSoToo() async throws {
        let harness = Self.slotHarness([])
        harness.channel.reply { _ in .failure(Self.otherKeyError) }
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        for delay in RemoteTerminalBridge.backoff.dropLast() {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay) == 1)
        }
        #expect(await harness.state { $0 == .unreachable } != nil)
        #expect(harness.bridge.snapshot.trouble == .untrusted(Self.otherKeyError))
    }

    @Test func aReconnectsLookupSaysSoToo() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.channel.reply { _ in .failure(Self.otherKeyError) }
        harness.bridge.networkAvailable(trigger: .network)
        for delay in RemoteTerminalBridge.backoff.dropLast() {
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay) == 1)
        }
        #expect(await harness.states.next { $0.trouble != nil }?.trouble == .untrusted(Self.otherKeyError))
        #expect(harness.bridge.snapshot.connection == .unreachable)
    }

    @Test(arguments: [
        policyClose("device unpaired"), policyClose("this device is not paired"), policyClose("not permitted: this device is not paired"),
        .refused("not permitted: this device is not paired"),
        .failed(.belfry(.http(status: 409, message: "not permitted: this device is not paired"))),
    ])
    func unpairedWhileConnectedStopsAsNotPaired(_ reason: GatewayStreamEnded.Reason) async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(reason, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.notPaired))
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.bridge.persistedRecord?.terminalID == "t1")
        harness.bridge.retryNow()
        #expect(try await harness.nextOpen().terminalID == "t1")
    }

    @Test(arguments: [BelfryCloseReason.ownerChanged, BelfryCloseReason.ownerRemoved, "not permitted: something new", ""])
    func anotherPolicyCloseIsRetried(_ reason: String) async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.policyClose(reason), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
    }

    // MARK: - A helper out of reach (#1254)

    /// A Tab that failed `tries` times because of `status`, waiting for its next try.
    static func withoutHelper(_ status: GatewayClient.Status = .unavailable("no helper"), tries: Int, slot: Bool = false) async throws -> RemoteTerminalBridgeFixtures.Harness {
        let harness = slot ? slotHarness([slotInfo("mine")]) : RemoteTerminalBridgeFixtures.Harness()
        harness.channel.setStatus(status)
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        for attempt in 1...tries {
            #expect(await harness.state { $0 == .reconnecting(attempt: attempt) } != nil)
            #expect(await harness.clock.waitForSleepers(1))
            #expect((harness.bridge.snapshot.trouble == nil) == (attempt < 3), "try \(attempt)")
            if attempt < tries { #expect(await harness.clock.advance(by: .seconds(30)) == 1) }
        }
        return harness
    }

    @Test(arguments: [false, true])
    func aMissingHelperIsNamedAfterTheThirdTry(slot: Bool) async throws {
        let harness = try await Self.withoutHelper(tries: 5, slot: slot)
        #expect(harness.bridge.snapshot.trouble == .helperUnavailable(.notRunning))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 5))
    }

    @Test func aHelperOfAnotherVersionIsNamedAsThat() async throws {
        let harness = try await Self.withoutHelper(.versionMismatch(gateway: 9, app: 1), tries: 3)
        #expect(harness.bridge.snapshot.trouble == .helperUnavailable(.otherVersion))
    }

    @Test func itsReturnClearsTheText() async throws {
        let harness = try await Self.withoutHelper(tries: 3)
        harness.channel.setStatus(RemoteServerDirectoryFixtures.connected)
        #expect(await harness.clock.advance(by: .seconds(30)) == 1)
        let open = try await harness.nextOpen()
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 3))
        #expect(harness.bridge.snapshot.trouble == nil)
        // The server's own failure isn't the helper's.
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 4))
        #expect(harness.bridge.snapshot.trouble == nil)
    }

    @Test func aNetworkChangeKeepsTheText() async throws {
        let harness = try await Self.withoutHelper(tries: 3)
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.trouble == .helperUnavailable(.notRunning))
        #expect(await harness.state { $0 == .reconnecting(attempt: 1) } != nil)
        #expect(harness.bridge.snapshot.trouble == .helperUnavailable(.notRunning))
        harness.bridge.networkUnavailable()
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.bridge.snapshot.trouble == nil)
    }

    /// How Belfry refuses to attach to a terminal that has ended.
    static let refusedAttach = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: "terminal t1 has exited"))

    @Test(arguments: [TerminalRole.controller, .observer])
    func aFailedAttachNamingAnEndedTerminalEndsTheTab(role: TerminalRole) async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: role))
        let all = Data("a\r\nb\r\n".utf8)
        harness.channel.reply(RemoteTerminalEndedOutputTests.server(kept: all, end: UInt64(all.count)))
        let open = try await harness.start()
        open.events(.ended(Self.refusedAttach, terminal: RemoteTerminalBridgeFixtures.info(state: .exited(code: 3))))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 3))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.sink.calls == [.discard, .replay(all)])
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(await RemoteTerminalEndedOutputTests.forgetsOnClose(harness) == (role == .controller))
    }

    /// Control was never had, so the terminal isn't this Tab's to forget.
    @Test func takeControlOfAnEndedTerminalEndsTheTab() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalEndedOutputTests.server(kept: Data(), end: 0))
        let first = try await harness.start()
        first.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        first.events(.frame(.replayEnd))
        harness.bridge.takeControl()
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        second.events(.ended(Self.refusedAttach, terminal: RemoteTerminalBridgeFixtures.info(state: .exited(code: 0))))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 0))
        #expect(harness.bridge.snapshot.role == .observer)
        #expect(harness.bridge.snapshot.takeControlError == nil)
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(!(await RemoteTerminalEndedOutputTests.forgetsOnClose(harness)))
    }

    @Test func aFailureWithAnAnswerFromTheServerNeverParks() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        var open = try await harness.start()
        for index in 0..<(RemoteTerminalBridge.backoff.count + 1) {
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: RemoteTerminalBridgeFixtures.info()))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: .seconds(30)) == 1)
            open = try await harness.nextOpen()
        }
    }

    @Test func aServerThatKeepsRefusingSaysWhy() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        let full = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: "too many observers"))
        var open = try await harness.start()
        for (reason, terminal, refusal) in [(full, RemoteTerminalBridgeFixtures.info(), "too many observers"), (RemoteTerminalBridgeFixtures.lost, RemoteTerminalBridgeFixtures.info(), nil), (full, RemoteTerminalBridgeFixtures.info(), "too many observers"), (full, nil, nil), (full, RemoteTerminalBridgeFixtures.info(), "too many observers")] {
            open.events(.ended(reason, terminal: terminal))
            #expect(harness.bridge.snapshot.refusal == refusal)
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: .seconds(30)) == 1)
            open = try await harness.nextOpen()
        }
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.refusal == nil)
    }

    @Test func gatewayUnavailableKeepsBackingOffAndNeverParks() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        var open = try await harness.start()
        for index in 0..<(RemoteTerminalBridge.backoff.count + 1) {
            open.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: .seconds(30)) == 1)
            open = try await harness.nextOpen()
        }
    }

    @Test func liveTabIgnoresNetworkEvents() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(open.handle.closed.buffered.isEmpty)
    }

    @Test func stoppedAndEndedTabsIgnoreNetworkBack() async throws {
        let stopped = RemoteTerminalBridgeFixtures.Harness()
        let first = try await stopped.start()
        first.events(.ended(.gone, terminal: nil))
        stopped.bridge.networkAvailable(trigger: .network)
        #expect(stopped.bridge.snapshot.connection == .stopped(.gone))

        let (ended, open) = try await Self.liveController()
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))
        ended.bridge.networkAvailable(trigger: .network)
        #expect(ended.bridge.snapshot.connection == .ended(exitCode: 0))
        #expect(stopped.channel.opens.buffered.isEmpty && ended.channel.opens.buffered.isEmpty)
    }

    @Test func retryNowReconnectsAParkedTab() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.retryNow()
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
    }

    @Test func parkedControllerKeepsItsControlClaimAndPersistedRecord() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.bridge.controlClaim == Self.claim("t1"))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        #expect(RemoteConnectionState.unreachable.isConnectedOrConnecting)
    }

    @Test func detachedControllerStopsAsReleasedWithoutRetry() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.detached, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.released))
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.bridge.controlClaim == nil)
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
    }

    @Test func releasedTabIgnoresNetworkBack() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.detached, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.connection == .stopped(.released))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func retryNowReconnectsAReleasedTab() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.detached, terminal: nil))
        harness.bridge.retryNow()
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
        #expect(second.role == .controller)
    }

    // MARK: - #1003: 4004 displaced, 1013 hand-off

    @Test func displacedControllerStopsWithoutRetry() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.displaced, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.displaced))
        #expect(harness.clock.pendingCount == 0)
        #expect(await harness.clock.advance(by: .seconds(60)) == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.bridge.controlClaim == nil)
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
    }

    @Test func displacedTabIgnoresNetworkBack() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.displaced, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        #expect(harness.bridge.snapshot.connection == .stopped(.displaced))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func retryNowReconnectsADisplacedTab() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.displaced, terminal: nil))
        harness.bridge.retryNow()
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
        #expect(second.role == .controller)
    }

    @Test func displacedIsNotANetworkFailure() {
        guard case .failed(let error) = Self.displaced else { Issue.record("expected a failure"); return }
        #expect(!RemoteTerminalBridge.isNetworkFailure(error))
        #expect(RemoteStopReason.classify(Self.displaced) == .stop(.displaced))
    }

    /// Belfry's exec hand-off: 1013, then an attach in the swap window is
    /// refused (1008 before replay), then the new image serves. Every attach
    /// resumes from the saved offset, never a full reset.
    @Test func handOffRefusalDuringTheSwapRetriesWithTheSavedOffset() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 3, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("abc".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data("hello".utf8))))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 8)
        #expect(harness.clock.pendingCount == 0)
        second.events(.ended(.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: "server restarting")), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let third = try await harness.nextOpen()
        #expect(third.since == 8)
        #expect(third.role == .controller)
        third.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 8, truncated: false, droppedBytes: 0))))
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.missedOutput == nil)
    }

    @Test func serverRestarting1013ReconnectsWithoutWaiting() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
        #expect(second.role == .controller)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func secondRestartBeforeLiveUsesTheBackoff() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        second.events(.ended(Self.restarting, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().terminalID == "t1")
    }

    @Test func postReplayDropWithAnotherControllerReconnectsAsObserver() async throws {
        let (harness, open) = try await Self.liveController()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")], capabilities: RemoteTerminalBridgeFixtures.offered))
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func postReplayDropWithNoControllerReconnectsAsControllerIfUncontrolled() async throws {
        let (harness, open) = try await Self.liveController(capabilities: RemoteTerminalBridgeFixtures.offered)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(second.ifUncontrolled)
    }

    @Test func reconnectDefersToAControllerTabHere() async throws {
        let controls = RemoteControlRegistry()
        let (harness, open) = try await Self.liveController(controls: controls)
        let tabHere = FakeControlHolder(Self.claim("t1"))
        controls.register(tabHere)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        withExtendedLifetime(tabHere) {}
    }

    @Test func reconnect4002AfterLiveSavesAsObserver() async throws {
        let (harness, open) = try await Self.liveController(capabilities: RemoteTerminalBridgeFixtures.offered)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.ifUncontrolled)
        second.events(.ended(.controlled, terminal: nil))
        let third = try await harness.nextOpen()
        #expect(third.role == .observer)
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func demotedTabNeverReconnectsAsController() async throws {
        let (harness, open) = try await Self.liveController(listing: [RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")])
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        // Control is free again, but the Tab doesn't take it back by itself.
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().role == .observer)
    }

    @Test func observerReconnectDoesNotProbe() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        _ = await harness.bridge.pendingControlLookup?.value
        while harness.channel.calls.buffered.count > 0 { _ = await harness.channel.calls.next() }
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        #expect(!harness.channel.calls.buffered.contains { Self.isList($0) })
    }

    /// An observer that saw folder and description `old`, dropped, and is back.
    /// The server lists `listed`, asked for only after the replay; `heard`
    /// comes on the new stream before that.
    private static func observerBack(listing listed: TerminalInfo, heard: [TerminalMetadata] = []) async throws -> TerminalMetadata? {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        defer { harness.bridge.close() }
        harness.channel.reply(RemoteTerminalBridgeFixtures.listing([]))
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        first.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/srv/old"))))
        first.events(.frame(.metadata(.descriptionChanged(to: "old"))))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/srv/old")
        #expect(harness.bridge.snapshot.metadata?.description == "old")
        harness.channel.reply(RemoteTerminalBridgeFixtures.listing([listed]))
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        let second = try await harness.nextOpen()
        for change in heard { second.events(.frame(.metadata(change))) }
        second.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        return harness.bridge.snapshot.metadata
    }

    private static func listed(folder: String?, description: String?) -> TerminalInfo {
        var info = RemoteTerminalBridgeFixtures.info()
        info.workingDirectory = folder
        info.description = description
        return info
    }

    @Test func anObserverThatReconnectsShowsTheFolderTheTerminalIsInNow() async throws {
        let shown = try await Self.observerBack(listing: Self.listed(folder: "/srv/new", description: "new"))
        #expect(shown?.workingDirectory == "/srv/new")
        #expect(shown?.description == "new")
    }

    @Test func aFolderHeardOnThisStreamWinsOverTheList() async throws {
        let shown = try await Self.observerBack(listing: Self.listed(folder: "/srv/new", description: "new"), heard: [TerminalMetadata(workingDirectory: "/srv/newer")])
        #expect(shown?.workingDirectory == "/srv/newer")
        #expect(shown?.description == "new", "only the folder was heard")
    }

    @Test(arguments: ["newer", nil])
    func aDescriptionHeardOnThisStreamWinsOverTheList(_ newer: String?) async throws {
        let shown = try await Self.observerBack(listing: Self.listed(folder: "/srv/new", description: "new"), heard: [.descriptionChanged(to: newer)])
        #expect(shown?.description == newer)
        #expect(shown?.workingDirectory == "/srv/new", "only the description was heard")
    }

    @Test func aDescriptionClearedMeanwhileIsCleared() async throws {
        let shown = try await Self.observerBack(listing: Self.listed(folder: "/srv/old", description: nil))
        #expect(shown?.description == nil)
        #expect(shown?.descriptionCleared == true)
    }

    @Test(arguments: ["", nil])
    func aListWithoutAFolderKeepsTheOldOne(_ folder: String?) async throws {
        let shown = try await Self.observerBack(listing: Self.listed(folder: folder, description: "new"))
        #expect(shown?.workingDirectory == "/srv/old")
        #expect(shown?.description == "new")
    }

    /// The Tab heard both on each stream but the last.
    @Test func aFolderHeardBeforeTheDropDoesNotCount() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        defer { harness.bridge.close() }
        harness.channel.reply(RemoteTerminalBridgeFixtures.listing([Self.listed(folder: "/srv/new", description: "new")]))
        var open = try await harness.start()
        for heard in ["/srv/one", "/srv/two"] {
            open.events(.frame(.metadata(TerminalMetadata(workingDirectory: heard))))
            open.events(.frame(.metadata(.descriptionChanged(to: heard))))
            open.events(.frame(.replayEnd))
            await harness.bridge.pendingControlLookup?.value
            #expect(harness.bridge.snapshot.metadata?.workingDirectory == heard)
            #expect(harness.bridge.snapshot.metadata?.description == heard)
            open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            try #require(await harness.clock.waitForSleepers(1))
            await harness.clock.advance(by: .seconds(1))
            open = try await harness.nextOpen()
        }
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/srv/new")
        #expect(harness.bridge.snapshot.metadata?.description == "new")
    }

    /// Another Mac took control: the list says where the terminal is, unless
    /// this stream already did.
    @Test(arguments: [false, true])
    func aTabThatLosesControlTakesFromTheListWhatItHasNotHeard(heard: Bool) async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        defer { harness.bridge.close() }
        harness.channel.reply(RemoteTerminalBridgeFixtures.listing([Self.listed(folder: "/srv/listed", description: "listed")]))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        if heard {
            open.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/srv/heard"))))
            open.events(.frame(.metadata(.descriptionChanged(to: "heard"))))
        }
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == (heard ? "/srv/heard" : "/srv/listed"))
        #expect(harness.bridge.snapshot.metadata?.description == (heard ? "heard" : "listed"))
    }

    @Test func parkedProjectSlotLooksAgainWhenTheNetworkComesBack() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")])
        harness.channel.reply { _ in .failure(.transport(domain: NSURLErrorDomain, code: -1009, message: "offline")) }
        harness.bridge.networkUnavailable()
        harness.bridge.start()
        harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        #expect(await harness.state { $0 == .unreachable } != nil)
        #expect(harness.clock.pendingCount == 0)
        harness.channel.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([Self.slotInfo("mine")]))
            default: .success(.done)
            }
        }
        harness.bridge.networkAvailable(trigger: .network)
        #expect(try await harness.nextOpen().terminalID == "mine")
    }

    @Test func coordinatorParksAndReconnectsARegisteredTab() async throws {
        let source = FakeRemoteNetworkEvents()
        let networkClock = TestClock()
        let network = RemoteNetworkCoordinator(source: source, clock: networkClock)
        let harness = RemoteTerminalBridgeFixtures.Harness(network: network)
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        #expect(source.isRunning)
        source.emit(.path(RemoteNetworkCoordinatorTests.wifi))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        source.emit(.path(RemoteNetworkCoordinatorTests.none))
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        source.emit(.path(RemoteNetworkCoordinatorTests.wifi))
        #expect(await networkClock.waitForSleepers(1))
        #expect(await networkClock.advance(by: RemoteNetworkCoordinator.settle) == 1)
        #expect(try await harness.nextOpen().terminalID == "t1")
        harness.bridge.close()
        #expect(!source.isRunning)
    }

    // MARK: Replay truncation (Belfry 0086)

    @Test func firstAttachAsksFromZero() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        #expect(open.since == 0)
    }

    @Test func reconnectSendsTheSavedOffset() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 100, end: 103, truncated: true, droppedBytes: 100))))
        open.events(.frame(.replay(Data("abc".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data("hello".utf8))))
        // A first attach's truncation is the terminal's history, not missed output.
        #expect(harness.bridge.snapshot.missedOutput == nil)
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 108)
    }

    @Test func truncatedReconnectReportsMissedOutput() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("abcd".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 4)
        second.events(.frame(.replayPosition(ReplayPosition(start: 900, end: 1000, truncated: true, droppedBytes: 896))))
        #expect(harness.bridge.snapshot.missedOutput == nil)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.missedOutput == RemoteMissedOutput(sequence: 1, droppedBytes: 896))
    }

    /// A stream that fails between a truncated `replayPosition` and
    /// `replayEnd` leaves the offset where the Tab's drawing stopped, so the
    /// next reply reports the whole gap.
    @Test func failedReplayReportsTheMissedOutputOnTheNextReconnect() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("abcd".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 4)
        second.events(.frame(.replayPosition(ReplayPosition(start: 900, end: 1000, truncated: true, droppedBytes: 896))))
        second.events(.frame(.replay(Data("x".utf8))))
        second.events(.ended(Self.restarting, terminal: nil))
        #expect(harness.bridge.snapshot.missedOutput == nil)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let third = try await harness.nextOpen()
        #expect(third.since == 4)
        third.events(.frame(.replayPosition(ReplayPosition(start: 950, end: 1000, truncated: true, droppedBytes: 946))))
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.missedOutput == RemoteMissedOutput(sequence: 1, droppedBytes: 946))
    }

    @Test func failedReplayAsksFromTheSameOffsetAgain() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("abcd".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 4)
        second.events(.frame(.replayPosition(ReplayPosition(start: 4, end: 10, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replay(Data("efg".utf8))))
        second.events(.ended(Self.restarting, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().since == 4)
    }

    @Test func untruncatedReconnectReportsNothing() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        second.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 5, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.missedOutput == nil)
    }

    @Test func noReplayPositionForgetsTheOffset() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 4, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 0)
        // An older server (or one the gateway didn't pass `since` to): no position.
        second.events(.frame(.replay(Data("xy".utf8))))
        second.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == 0)
    }

    /// A server older than Belfry 0087: the `error` text decides.
    @Test func sincePastTheOutputReattachesFromZero() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 50, end: 50, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 50)
        second.events(.ended(.refused("since 50 is past the terminal's output (3)"), terminal: nil))
        let third = try await harness.nextOpen()
        #expect(third.since == 0)
        #expect(third.role == .controller)
        #expect(harness.clock.pendingCount == 0)
    }

    /// A server older than Belfry 0087: the `error` text decides.
    @Test func sinceNotSupportedReattachesWithoutIt() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        open.events(.ended(.refused("this server can't report output offsets"), terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == nil)
        #expect(harness.bridge.snapshot.connection == .connecting)
        second.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == nil)
    }

    /// A server older than Belfry 0087: the `error` text decides.
    @Test func otherRefusalsStillStop() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        open.events(.ended(.refused("observe only"), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.refused("observe only")))
    }

    // MARK: Refusal reasons (Belfry 0087)

    static func refuse(_ open: FakeRemoteChannel.Open, reason: String, text: String) {
        open.events(.frame(.refusal(StreamRefusal(reason: reason, message: text))))
        open.events(.ended(.refused(text), terminal: nil))
    }

    @Test func refusalReasonSincePastEndReattachesFromZero() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 50, end: 50, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == 50)
        // Text the pre-0087 match wouldn't recognise: the reason decides.
        Self.refuse(second, reason: StreamRefusalReason.sincePastEnd, text: "offset gone")
        let third = try await harness.nextOpen()
        #expect(third.since == 0)
        #expect(third.role == .controller)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func refusalReasonOffsetsUnsupportedReattachesWithoutSince() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 50, end: 50, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.ended(Self.restarting, terminal: nil))
        let second = try await harness.nextOpen()
        Self.refuse(second, reason: StreamRefusalReason.offsetsUnsupported, text: "no offsets here")
        let third = try await harness.nextOpen()
        #expect(third.since == nil)
        third.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == nil)
    }

    /// Text the pre-0087 match would retry; the reason says it's a client bug.
    @Test func refusalReasonBadReplayParamsStops() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        let text = "since must be a byte offset"
        Self.refuse(open, reason: StreamRefusalReason.badReplayParams, text: text)
        #expect(harness.bridge.snapshot.connection == .stopped(.refused(text)))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func unknownRefusalReasonStops() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        let text = "since 9 is past the terminal's output (3)"
        Self.refuse(open, reason: "somethingNew", text: text)
        #expect(harness.bridge.snapshot.connection == .stopped(.refused(text)))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// A stream's `refusal` frame is forgotten when the next one opens: a
    /// frameless refusal after it falls back to the text.
    @Test func refusalReasonDoesNotCarryToTheNextStream() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        open.events(.frame(.refusal(StreamRefusal(reason: StreamRefusalReason.badReplayParams, message: "x"))))
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: RemoteTerminalBridge.backoff[0]) == 1)
        let second = try await harness.nextOpen()
        second.events(.ended(.refused("since 0 is past the terminal's output (3)"), terminal: nil))
        let third = try await harness.nextOpen()
        #expect(third.since == 0)
        #expect(third.role == .controller)
    }
}

nonisolated struct RemoteSinceRetryTests {
    typealias Retry = RemoteTerminalBridge.SinceRetry

    static let cases: [(StreamRefusal?, String, Retry?)] = [
        (StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "m"), "m", .fromZero),
        (StreamRefusal(reason: StreamRefusalReason.offsetsUnsupported, message: "m"), "m", .withoutSince),
        (StreamRefusal(reason: StreamRefusalReason.badReplayParams, message: "m"), "m", nil),
        (StreamRefusal(reason: "somethingNew", message: "m"), "m", nil),
        // The reason wins over text the older match would read differently.
        (StreamRefusal(reason: StreamRefusalReason.badReplayParams, message: "since 9 is past the terminal's output (3)"), "since 9 is past the terminal's output (3)", nil),
        (StreamRefusal(reason: StreamRefusalReason.offsetsUnsupported, message: "since 9 is past the terminal's output (3)"), "since 9 is past the terminal's output (3)", .withoutSince),
        (nil, "since 9 is past the terminal's output (3)", .fromZero),
        (nil, "this server can't report output offsets", .withoutSince),
        (nil, "since must be a byte offset", .withoutSince),
        (nil, "observe only", nil),
    ]

    @Test(arguments: cases)
    func sinceRetry(refusal: StreamRefusal?, text: String, expected: Retry?) {
        #expect(RemoteTerminalBridge.sinceRetry(refusal: refusal, text: text) == expected)
    }
}

nonisolated struct RemoteStopReasonClassifyTests {
    @Test func classify1013IsReconnectNow() {
        #expect(RemoteStopReason.classify(RemoteTerminalBridgeTests.restarting) == .reconnectNow)
    }

    @Test func classifyOtherTransportIsRetry() {
        #expect(RemoteStopReason.classify(RemoteTerminalBridgeFixtures.lost) == .retry)
        #expect(RemoteStopReason.classify(.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: "x"))) == .retry)
    }

    @Test func classify4003IsReleasedStop() {
        #expect(RemoteStopReason.classify(RemoteTerminalBridgeTests.detached) == .stop(.released))
    }

    @Test func networkFailureExcludesDetached() {
        #expect(!RemoteTerminalBridge.isNetworkFailure(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.detached, message: "detached")))
    }

    @Test(arguments: [BelfryCloseCode.policy, BelfryCloseCode.permissionsChanged, BelfryCloseCode.controlled, 1011])
    func belfryCloseCodesAreNotNetworkFailures(code: Int) {
        #expect(!RemoteTerminalBridge.isNetworkFailure(.transport(domain: GatewayCallError.belfryStreamDomain, code: code, message: "x")))
    }

    @Test func networkFailureExcludes1013AndAMissingHelper() {
        #expect(RemoteTerminalBridge.isNetworkFailure(.transport(domain: NSURLErrorDomain, code: -1009, message: "offline")))
        #expect(!RemoteTerminalBridge.isNetworkFailure(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.tryAgainLater, message: "x")))
        #expect(!RemoteTerminalBridge.isNetworkFailure(.gatewayUnavailable(reason: "closed")))
    }
}

// MARK: - Typing that may not have arrived (#1115)

nonisolated extension RemoteTerminalBridgeTests {
    static let nothingPrinted = StreamFrame.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))

    private static func goLive(_ open: FakeRemoteChannel.Open) {
        open.events(.frame(nothingPrinted))
        open.events(.frame(.replayEnd))
    }

    /// Drops the stream and waits out the first backoff.
    private static func reconnect(_ harness: RemoteTerminalBridgeFixtures.Harness, dropping open: FakeRemoteChannel.Open, while disconnected: () -> Void = {}) async throws -> FakeRemoteChannel.Open {
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        disconnected()
        #expect(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        return try await harness.nextOpen()
    }

    @Test func keysTypedJustBeforeADropAreMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("typed\r".utf8))
        let second = try await Self.reconnect(harness, dropping: first)
        #expect(harness.bridge.snapshot.lostInput == nil)
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        // Never sent again.
        #expect(second.handle.sent.buffered == [.resize(RemoteTerminalBridgeFixtures.grid)])
    }

    @Test func keysTypedWhileReconnectingAreMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        let second = try await Self.reconnect(harness, dropping: first) { harness.bridge.handleWrite(Data("ls\r".utf8)) }
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        #expect(second.handle.sent.buffered == [.resize(RemoteTerminalBridgeFixtures.grid)])
    }

    @Test func keysTypedWhileUnreachableAreMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        harness.bridge.handleWrite(Data("ls\r".utf8))
        harness.bridge.networkAvailable(trigger: .network)
        Self.goLive(try await harness.nextOpen())
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func keysTypedBeforeTheReplayEndsAreMentioned() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        harness.bridge.handleWrite(Data("ls\r".utf8))
        Self.goLive(open)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    // MARK: A Return after a lost piece of a line (#1272)

    /// What the second stream got after its size.
    private static func typed(on open: FakeRemoteChannel.Open) -> [String] {
        open.handle.sent.buffered.compactMap { if case .sequencedInput(_, let data) = $0 { String(decoding: data, as: UTF8.self) } else { nil } }
    }

    /// The user checklist's third step; the last piece of `rm -rf ./x` comes
    /// after the reconnect.
    @Test(arguments: [true, false])
    func theRestOfAHalfLostLineDoesNotRun(typedWhileAway: Bool) async throws {
        let (harness, first) = try await Self.liveController()
        if !typedWhileAway { harness.bridge.handleWrite(Data("rm -rf ".utf8)) }
        let second = try await Self.reconnect(harness, dropping: first) {
            if typedWhileAway { harness.bridge.handleWrite(Data("rm -rf ".utf8)) }
        }
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        for key in ["./x", "\r"] { harness.bridge.handleWrite(Data(key.utf8)) }
        #expect(Self.typed(on: second) == ["./x"])
        #expect(harness.bridge.snapshot.lostInput?.sequence == 2)
        #expect(harness.bridge.snapshot.lostInput?.keptReturn == true)
        harness.bridge.handleWrite(Data("\r".utf8))
        #expect(Self.typed(on: second) == ["./x", "\r"])
        #expect(harness.bridge.snapshot.lostInput?.sequence == 2)
    }

    /// `rm -rf ` was answered, so the terminal has it, and `x` with its Return
    /// never went out: the next line would be joined to the first.
    @Test func aLineWhoseEndWasLostDoesNotTakeTheNextOne() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("rm -rf ".utf8))
        first.events(.frame(.inputAck(seq: 1)))
        let second = try await Self.reconnect(harness, dropping: first) { harness.bridge.handleWrite(Data("x\r".utf8)) }
        Self.goLive(second)
        for key in ["y", "\r"] { harness.bridge.handleWrite(Data(key.utf8)) }
        #expect(Self.typed(on: second) == ["y"])
    }

    @Test func aFinishedLineLostHoldsNothingBack() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("make\r".utf8))
        let second = try await Self.reconnect(harness, dropping: first)
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        harness.bridge.handleWrite(Data("ls\r".utf8))
        #expect(Self.typed(on: second) == ["ls\r"])
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func aReconnectWithoutTypingHoldsNothingBack() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("ls".utf8))
        first.events(.frame(.inputAck(seq: 1)))
        let second = try await Self.reconnect(harness, dropping: first)
        Self.goLive(second)
        harness.bridge.handleWrite(Data("\r".utf8))
        #expect(Self.typed(on: second) == ["\r"])
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func aServerWithoutAnswersDoesNotMakeTheLinesGrow() {
        var lines = RemoteTypedLines()
        lines.sent(Data("a".utf8), seq: 1)
        for seq in 2...UInt64(3 * RemoteTypedLines.limit) { lines.sent(Data("\r".utf8), seq: seq) }
        #expect(lines.mayBeMidLine, "what was forgotten still counts")
        lines.answered(UInt64(3 * RemoteTypedLines.limit))
        #expect(!lines.mayBeMidLine)
        #expect(lines == RemoteTypedLines())
    }

    @Test func acknowledgedKeysAreNotMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("a".utf8))
        harness.bridge.handleWrite(Data("b".utf8))
        first.events(.frame(.inputAck(seq: 1)))
        first.events(.frame(.inputAck(seq: 2)))
        Self.goLive(try await Self.reconnect(harness, dropping: first))
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func partlyAcknowledgedPasteIsMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(PasteFixture.bracketed(PasteFixture.text(bytes: 700 * 1024)))
        let numbers = first.handle.sent.buffered.compactMap { if case .sequencedInput(let seq, _) = $0 { seq } else { nil } }
        #expect(numbers == [1, 2, 3])
        first.events(.frame(.inputAck(seq: 1)))
        first.events(.frame(.inputAck(seq: 2)))
        Self.goLive(try await Self.reconnect(harness, dropping: first))
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func aSecondReconnectDoesNotRepeatTheNotice() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("typed\r".utf8))
        let second = try await Self.reconnect(harness, dropping: first)
        Self.goLive(second)
        Self.goLive(try await Self.reconnect(harness, dropping: second))
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func severalAttemptsGiveOneNotice() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("typed\r".utf8))
        let second = try await Self.reconnect(harness, dropping: first) { harness.bridge.handleWrite(Data("more".utf8)) }
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.handleWrite(Data("still".utf8))
        #expect(harness.bridge.snapshot.lostInput == nil)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(2)) == 1)
        Self.goLive(try await harness.nextOpen())
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func mouseFocusAndQueryRepliesAreNotMentioned() async throws {
        let (harness, first) = try await Self.liveController()
        let reports = ["\u{1B}[I", "\u{1B}[<35;4;4M\u{1B}[<35;5;4M", "\u{1B}[?62;22c"].map { Data($0.utf8) }
        for report in reports { harness.bridge.handleWrite(report) }
        #expect(first.handle.sent.buffered == [.resize(RemoteTerminalBridgeFixtures.grid)] + reports.map { .input($0) })
        let second = try await Self.reconnect(harness, dropping: first) {
            for report in reports { harness.bridge.handleWrite(report) }
        }
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func takeControlAndObserveOnlyMentionNothing() async throws {
        let (harness, _) = try await Self.liveController()
        harness.bridge.handleWrite(Data("typed\r".utf8))
        harness.bridge.observeOnly()
        let observer = try await harness.nextOpen()
        #expect(observer.role == .observer)
        Self.goLive(observer)
        #expect(harness.bridge.snapshot.lostInput == nil)
        harness.bridge.handleWrite(Data("read-only".utf8))
        harness.bridge.takeControl()
        let controller = try await harness.nextOpen()
        Self.goLive(controller)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func exitAfterTypingMentionsNothing() async throws {
        let (harness, first) = try await Self.liveController()
        harness.bridge.handleWrite(Data("exit\r".utf8))
        first.events(.frame(.exited(code: 0, runtimeMilliseconds: 5)))
        first.events(.ended(.finished, terminal: nil))
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 0))
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func anObserversKeysMentionNothing() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info()], capabilities: nil))
        let first = try await harness.start()
        Self.goLive(first)
        harness.bridge.handleWrite(Data("x".utf8))
        let second = try await Self.reconnect(harness, dropping: first) { harness.bridge.handleWrite(Data("y".utf8)) }
        Self.goLive(second)
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func anAckFromAnOlderStreamIsIgnored() async throws {
        let (harness, first) = try await Self.liveController()
        let second = try await Self.reconnect(harness, dropping: first)
        Self.goLive(second)
        harness.bridge.handleWrite(Data("typed\r".utf8))
        first.events(.frame(.inputAck(seq: 1)))
        Self.goLive(try await Self.reconnect(harness, dropping: second))
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
    }

    @Test func typedInputIsSentBeforeAnyAck() async throws {
        let (harness, first) = try await Self.liveController()
        for text in ["a", "b", "c"] { harness.bridge.handleWrite(Data(text.utf8)) }
        #expect(first.handle.sent.buffered == [
            .resize(RemoteTerminalBridgeFixtures.grid), .sequencedInput(seq: 1, Data("a".utf8)), .sequencedInput(seq: 2, Data("b".utf8)), .sequencedInput(seq: 3, Data("c".utf8)),
        ])
    }
}
