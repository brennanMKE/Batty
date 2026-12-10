// RemoteTerminalBridgeNetworkTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

// MARK: - Network changes, 1013 and reconnect roles (#0846)

nonisolated extension RemoteTerminalBridgeTests {
    static let lost = GatewayStreamEnded.Reason.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost"))
    static let restarting = GatewayStreamEnded.Reason.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.tryAgainLater, message: "server restarting"))

    /// A live controller whose server lists `list` and offers `capabilities`.
    static func liveController(listing list: [TerminalInfo] = [info()], capabilities: [String]? = nil, controls: RemoteControlRegistry? = nil) async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(controls: controls)
        harness.channel.reply(Self.serving(list, capabilities: capabilities))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        return (harness, open)
    }

    @Test func offlineWhileReconnectingParksWithoutABackoffTick() async throws {
        let (harness, open) = try await Self.liveController()
        open.events(.ended(Self.lost, terminal: nil))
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
        open.events(.ended(Self.lost, terminal: nil))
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
        open.events(.ended(Self.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        let second = try await harness.nextOpen()
        second.events(.ended(Self.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func backoffReachingTheCapParksAsUnreachable() async throws {
        let (harness, first) = try await Self.liveController()
        var open = first
        for (index, delay) in RemoteTerminalBridge.backoff.dropLast().enumerated() {
            open.events(.ended(Self.lost, terminal: nil))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay) == 1)
            open = try await harness.nextOpen()
        }
        open.events(.ended(Self.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func gatewayUnavailableKeepsBackingOffAndNeverParks() async throws {
        let harness = Harness()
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
        let stopped = Harness()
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
        open.events(.ended(Self.lost, terminal: nil))
        harness.bridge.retryNow()
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
    }

    @Test func parkedControllerKeepsItsControlClaimAndPersistedRecord() async throws {
        let (harness, open) = try await Self.liveController()
        harness.bridge.networkUnavailable()
        open.events(.ended(Self.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.bridge.controlClaim == Self.claim("t1"))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        #expect(RemoteConnectionState.unreachable.isConnectedOrConnecting)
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
        harness.channel.reply(Self.serving([Self.info(controller: "MacBook Pro")], capabilities: Self.offered))
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func postReplayDropWithNoControllerReconnectsAsControllerIfUncontrolled() async throws {
        let (harness, open) = try await Self.liveController(capabilities: Self.offered)
        open.events(.ended(Self.lost, terminal: nil))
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
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        withExtendedLifetime(tabHere) {}
    }

    @Test func reconnect4002AfterLiveSavesAsObserver() async throws {
        let (harness, open) = try await Self.liveController(capabilities: Self.offered)
        open.events(.ended(Self.lost, terminal: nil))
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
        let (harness, open) = try await Self.liveController(listing: [Self.info(controller: "MacBook Pro")])
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        // Control is free again, but the Tab doesn't take it back by itself.
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
        second.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().role == .observer)
    }

    @Test func observerReconnectDoesNotProbe() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        _ = await harness.bridge.pendingControlLookup?.value
        while harness.channel.calls.buffered.count > 0 { _ = await harness.channel.calls.next() }
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        #expect(!harness.channel.calls.buffered.contains { Self.isList($0) })
    }

    @Test func parkedProjectSlotLooksAgainWhenTheNetworkComesBack() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")])
        harness.channel.reply { _ in .failure(.transport(domain: NSURLErrorDomain, code: -1009, message: "offline")) }
        harness.bridge.networkUnavailable()
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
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
        let harness = Harness(network: network)
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
        #expect(source.isRunning)
        source.emit(.path(RemoteNetworkCoordinatorTests.wifi))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        source.emit(.path(RemoteNetworkCoordinatorTests.none))
        open.events(.ended(Self.lost, terminal: nil))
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
        let harness = Harness()
        let open = try await harness.start()
        #expect(open.since == 0)
    }

    @Test func reconnectSendsTheSavedOffset() async throws {
        let harness = Harness()
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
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
        let harness = Harness()
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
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

    @Test func untruncatedReconnectReportsNothing() async throws {
        let harness = Harness()
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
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
        let harness = Harness()
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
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

    @Test func sincePastTheOutputReattachesFromZero() async throws {
        let harness = Harness()
        harness.channel.reply(Self.serving([Self.info()], capabilities: nil))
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

    @Test func sinceNotSupportedReattachesWithoutIt() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.ended(.refused("this server can't report output offsets"), terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.since == nil)
        #expect(harness.bridge.snapshot.connection == .connecting)
        second.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == nil)
    }

    @Test func otherRefusalsStillStop() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.ended(.refused("observe only"), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.refused("observe only")))
    }
}

nonisolated struct RemoteStopReasonClassifyTests {
    @Test func classify1013IsReconnectNow() {
        #expect(RemoteStopReason.classify(RemoteTerminalBridgeTests.restarting) == .reconnectNow)
    }

    @Test func classifyOtherTransportIsRetry() {
        #expect(RemoteStopReason.classify(RemoteTerminalBridgeTests.lost) == .retry)
        #expect(RemoteStopReason.classify(.failed(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.policy, message: "x"))) == .retry)
    }

    @Test func networkFailureExcludes1013AndAMissingHelper() {
        #expect(RemoteTerminalBridge.isNetworkFailure(.transport(domain: NSURLErrorDomain, code: -1009, message: "offline")))
        #expect(!RemoteTerminalBridge.isNetworkFailure(.transport(domain: GatewayCallError.belfryStreamDomain, code: BelfryCloseCode.tryAgainLater, message: "x")))
        #expect(!RemoteTerminalBridge.isNetworkFailure(.gatewayUnavailable(reason: "closed")))
    }
}
