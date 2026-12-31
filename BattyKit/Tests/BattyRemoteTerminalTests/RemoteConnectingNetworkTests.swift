// RemoteConnectingNetworkTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The network changes while a Tab connects, or listens, for the first time (#1279).
nonisolated struct RemoteConnectingNetworkTests {
    typealias Base = RemoteTerminalBridgeTests
    typealias Listening = RemoteTerminalBridgeListenTests

    /// As long as the network is quiet before the Tabs hear of a change.
    static let settle = RemoteNetworkCoordinator.settle

    /// Input typed meanwhile was never sent, and isn't sent now either.
    @Test(arguments: [RemoteNetworkTrigger.network, .wake])
    func aConnectingTabStartsAgainWhenTheNetworkChanges(trigger: RemoteNetworkTrigger) async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let first = try await harness.start()
        harness.bridge.handleWrite(Data("x".utf8))
        await harness.clock.advance(by: Self.settle)
        harness.bridge.networkAvailable(trigger: trigger)
        let second = try await harness.nextOpen()
        #expect(first.handle.closed.buffered == [true])
        #expect(second.role == .controller)
        #expect(harness.states.buffered.isEmpty)
        #expect(harness.bridge.snapshot.connection == .connecting)

        // The first one's late answer changes nothing.
        first.events(.frame(.replayEnd))
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .connecting)

        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.snapshot.lostInput != nil)
        harness.bridge.handleWrite(Data("y".utf8))
        guard case .sequencedInput(_, Data("y".utf8))? = second.handle.sent.buffered.last else {
            Issue.record("the key wasn't sent")
            return
        }
        #expect(second.handle.sent.buffered.dropLast() == [.resize(RemoteTerminalBridgeFixtures.grid)])
        #expect(first.handle.sent.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
    }

    /// It goes at once to an unreachable server's text, as a reconnect does.
    @Test func aServerThatIsNotOnTheNewNetworkIsUnreachable() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        _ = try await harness.start()
        await harness.clock.advance(by: Self.settle)
        harness.bridge.networkAvailable(trigger: .network)
        try await harness.nextOpen().events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.clock.pendingCount == 0)
    }

    /// Begun after the change, since the signal comes `settle` after it.
    @Test func aYoungTryIsLeftAlone() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        await harness.clock.advance(by: Self.settle - .milliseconds(1))
        harness.bridge.networkAvailable(trigger: .network)
        await harness.bridge.pendingAttach?.value
        #expect(open.handle.closed.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func aTryThatWasAnsweredIsLeftAlone() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        let open = try await harness.start()
        open.events(.frame(.geometry(RemoteTerminalBridgeFixtures.grid)))
        await harness.clock.advance(by: Self.settle)
        harness.bridge.networkAvailable(trigger: .network)
        await harness.bridge.pendingAttach?.value
        #expect(open.handle.closed.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    // MARK: - Creates

    @Test(arguments: [RemoteTerminalRequest.projectSlot(Base.slot), RemoteCreateWaitHarness.byHand])
    func aConnectingTabWithACreateUnderWayIsLeftAlone(_ request: RemoteTerminalRequest) async throws {
        let harness = RemoteSlotCreateTests.Harness(request: request)
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        await harness.clock.advance(by: .seconds(30))
        harness.bridge.networkAvailable(trigger: .network)
        harness.answerCreated()
        let open = try #require(await harness.openedOrStopped())
        harness.expectLive(on: open, "new1")
        #expect(harness.channel.createCount == 1)
        #expect(harness.channel.inner.opens.buffered.isEmpty)
    }

    /// The new terminal's first attach starts over, without a second create.
    @Test func aNewTerminalsAttachStartsAgain() async throws {
        let harness = RemoteSlotCreateTests.Harness()
        defer { harness.bridge.close() }
        try await harness.startToCreate()
        harness.answerCreated()
        let first = try #require(await harness.openedOrStopped())
        await harness.bridge.pendingAttach?.value
        await harness.clock.advance(by: Self.settle)
        harness.bridge.networkAvailable(trigger: .network)
        harness.expectLive(on: try #require(await harness.channel.inner.opens.next()), "new1")
        #expect(first.handle.closed.buffered == [true])
        #expect(harness.channel.createCount == 1)
    }

    /// Start My Own sends its create outside the line, and says `connecting` meanwhile.
    @Test func startMyOwnsCreateIsLeftAlone() async throws {
        let harness = RemoteSlotCreateTests.Harness()
        defer { harness.bridge.close() }
        harness.serve([Base.slotInfo("theirs", creatorKey: "other", client: "other")])
        harness.start()
        try #require(await harness.openedOrStopped()).events(.frame(.replayEnd))
        try #require(harness.bridge.snapshot.connection == .live(.observer))
        harness.bridge.startOwn(Base.slot, onCreated: { _ in })
        try #require(await harness.channel.createStarted.next() == 1)
        #expect(harness.bridge.snapshot.connection == .connecting)
        await harness.clock.advance(by: .seconds(30))
        harness.bridge.networkAvailable(trigger: .network)
        harness.answerCreated()
        harness.expectLive(on: try #require(await harness.channel.inner.opens.next()), "new1")
        #expect(harness.channel.createCount == 1)
    }

    /// Its first lookup waits at the old address; nothing was created yet.
    @Test func aProjectTabsLookupStartsAgain() async throws {
        let channel = HeldLookupChannel()
        let clock = TestClock()
        channel.inner.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Base.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([Base.slotInfo("mine")]))
            default: .success(.done)
            }
        }
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .projectSlot(Base.slot), channel: channel, clock: clock, clientName: "batty")
        defer { bridge.close() }
        bridge.setSink(RecordingRemoteSink())
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        try #require(await channel.lookupStarted.next() == true)
        let older = try #require(bridge.pendingAttach)
        await clock.advance(by: Self.settle)
        bridge.networkAvailable(trigger: .network)
        try #require(await channel.lookupCancelled.next() == true)
        let open = try #require(await channel.inner.opens.next())
        channel.letFail.put(true)
        await older.value
        #expect(open.terminalID == "mine")
        open.events(.frame(.replayEnd))
        #expect(bridge.snapshot.connection == .live(.controller))
        #expect(!channel.inner.calls.buffered.contains { if case .create = $0 { true } else { false } })
    }

    // MARK: - Listening

    /// The Tab keeps its place, the next one starts when it is live, and
    /// nothing counts as a failure. All show one terminal, so the first has
    /// control, before and after.
    @Test func aListeningTryStartsAgainWhenTheNetworkChanges() async throws {
        let controls = RemoteControlRegistry()
        let tabs = (0...RemoteListenQueue.limit).map { _ in Listening.Harness(controls: controls) }
        for tab in tabs { tab.bridge.start() }
        controls.listens.open(pins: [RemoteTerminalBridgeFixtures.server.pin])
        var first: [FakeRemoteChannel.Open] = []
        for tab in tabs.dropLast() { first.append(try await tab.nextOpen()) }
        let last = try #require(tabs.last)
        for tab in tabs { await tab.clock.advance(by: Self.settle) }
        for tab in tabs { tab.bridge.networkAvailable(trigger: .network) }

        #expect(controls.listens.waitingForTesting(pin: RemoteTerminalBridgeFixtures.server.pin) == [last.bridge.tabID])
        for (tab, old) in zip(tabs, first) {
            let open = try await tab.nextOpen()
            #expect(old.handle.closed.buffered == [true])
            #expect(open.role == old.role && open.ifUncontrolled == old.ifUncontrolled)
            old.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            #expect(tab.states.buffered.isEmpty)
            #expect(tab.connection == .connecting)
            open.replay("$ ")
            #expect(tab.connection == .live(old.role))
            #expect(tab.channel.opens.buffered.isEmpty)
        }
        // Each of them went live at once, so the line never paused.
        try await last.nextOpen().replay("$ ")
        #expect(last.connection == .live(.observer))
    }

    @Test func aListeningTryThatFailsAfterwardsCountsOnce() async throws {
        let harness = Listening.Harness()
        _ = try await harness.listen()
        await harness.clock.advance(by: Self.settle)
        harness.bridge.networkAvailable(trigger: .network)
        let second = try await harness.nextOpen()
        #expect(harness.outcomes.buffered.isEmpty)
        second.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.outcomes.buffered == [.unreachable])
        #expect(harness.states.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
    }

    /// The change can fall anywhere between the first step of a try and its stream.
    @Test func whateverTheMomentOneStreamStays() async throws {
        for _ in 0..<50 {
            let harness = RemoteTerminalBridgeFixtures.Harness()
            harness.bridge.start()
            harness.bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            var tries = [harness.bridge.pendingAttach]
            for trigger in [RemoteNetworkTrigger.network, .wake] {
                await harness.clock.advance(by: Self.settle)
                harness.bridge.networkAvailable(trigger: trigger)
                tries.append(harness.bridge.pendingAttach)
            }
            for task in tries { await task?.value }
            let open = harness.channel.opens.buffered.filter { $0.handle.closed.buffered.isEmpty }
            #expect(open.count == 1)
            try #require(open.first).events(.frame(.replayEnd))
            #expect(harness.bridge.snapshot.connection == .live(.controller))
        }
    }
}
