// RemoteParkedTabTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Tab that gave up on its server hears that the server answers again (#1281).
nonisolated struct RemoteParkedTabTests {
    typealias Base = RemoteTerminalBridgeTests
    typealias Ended = RemoteTerminalEndedOutputTests
    typealias Listening = RemoteTerminalBridgeListenTests

    private static let away = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "refused")

    /// Drops the Tab's stream, and lets the one try after the network came
    /// back fail, so that it waits, online.
    private static func park(_ bridge: RemoteTerminalBridge, _ channel: FakeRemoteChannel, dropping open: FakeRemoteChannel.Open?) async {
        channel.reply { _ in .failure(away) }
        bridge.networkUnavailable()
        open?.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        bridge.networkAvailable(trigger: .network)
        await bridge.pendingAttach?.value
        #expect(bridge.snapshot.connection == .unreachable)
        #expect(bridge.waitsForServer)
    }

    /// A Tab that had control of `t1`, whose server went away and now lists `list`.
    private static func parked(listing list: [TerminalInfo] = [RemoteTerminalBridgeFixtures.info()], controls: RemoteControlRegistry? = nil) async throws -> RemoteTerminalBridgeFixtures.Harness {
        let (harness, open) = try await Base.liveController(controls: controls)
        await park(harness.bridge, harness.channel, dropping: open)
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving(list, capabilities: RemoteTerminalBridgeFixtures.offered))
        while !harness.states.buffered.isEmpty { _ = await harness.states.next() }
        while !harness.channel.calls.buffered.isEmpty { _ = await harness.channel.calls.next() }
        return harness
    }

    private static func answer(_ bridge: RemoteTerminalBridge) -> (Bool, AsyncMailbox<Bool>) {
        let done = AsyncMailbox<Bool>()
        return (bridge.serverAnswered { done.put(true) }, done)
    }

    @Test func aParkedTabComesBackWhenItsServerAnswers() async throws {
        let harness = try await Self.parked()
        harness.bridge.handleWrite(Data("lost".utf8))
        let (starts, done) = Self.answer(harness.bridge)
        #expect(starts)
        let open = try await harness.nextOpen()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(harness.states.buffered.isEmpty, "the strip doesn't change during the try")
        #expect(done.buffered.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(await done.next() == true)
        #expect(harness.states.buffered.map(\.connection) == [.live(.controller)])
        // What was typed meanwhile isn't sent now, and the Tab says so.
        #expect(harness.bridge.snapshot.lostInput != nil)
        #expect(open.handle.sent.buffered == [.resize(RemoteTerminalBridgeFixtures.grid)])
        #expect(harness.clock.pendingCount == 0)
        #expect(done.buffered.isEmpty)
    }

    @Test func aParkedTabStaysParkedUntilItsServerAnswers() async throws {
        let harness = try await Self.parked()
        #expect(await harness.clock.advance(by: .seconds(86_400)) == 0)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.channel.calls.buffered.isEmpty)
        #expect(harness.bridge.snapshot.connection == .unreachable)
    }

    /// Its list works and its streams don't, or it is gone again.
    @Test(arguments: [true, false])
    func aFailedTryAfterAnAnswerParksAgainAtOnce(listWorks: Bool) async throws {
        let harness = try await Self.parked()
        if !listWorks { harness.channel.reply { _ in .failure(Self.away) } }
        for _ in 1...3 {
            let (starts, done) = Self.answer(harness.bridge)
            #expect(starts)
            if listWorks {
                try await harness.nextOpen().events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
            }
            #expect(await done.next() == true)
            #expect(harness.bridge.waitsForServer)
            #expect(harness.clock.pendingCount == 0)
        }
        #expect(harness.states.buffered.allSatisfy { $0.connection == .unreachable && $0.trouble == nil })
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func aSecondAnswerDuringATryStartsNoOther() async throws {
        let harness = try await Self.parked()
        #expect(Self.answer(harness.bridge).0)
        #expect(!Self.answer(harness.bridge).0)
        let open = try await harness.nextOpen()
        #expect(!Self.answer(harness.bridge).0)
        #expect(open.handle.closed.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(!Self.answer(harness.bridge).0)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func anAnswerWhileOfflineChangesNothing() async throws {
        let harness = try await Self.parked()
        harness.bridge.networkUnavailable()
        #expect(!Self.answer(harness.bridge).0)
        #expect(harness.channel.calls.buffered.isEmpty)
        harness.bridge.networkAvailable(trigger: .wake)
        try await harness.nextOpen().events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func goingOfflineEndsTheTry() async throws {
        let harness = try await Self.parked()
        let (_, done) = Self.answer(harness.bridge)
        let open = try await harness.nextOpen()
        harness.bridge.networkUnavailable()
        #expect(await done.next() == true)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .unreachable)
        #expect(!harness.bridge.waitsForServer)
        #expect(harness.clock.pendingCount == 0)
    }

    /// The server takes the stream and stays silent, so the try has no end of its own.
    @Test func tryAgainEndsTheTry() async throws {
        let harness = try await Self.parked()
        let (_, done) = Self.answer(harness.bridge)
        let silent = try await harness.nextOpen()
        harness.bridge.retryNow()
        #expect(await done.next() == true)
        let open = try await harness.nextOpen()
        #expect(silent.handle.closed.buffered.count == 1)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(done.buffered.isEmpty)
    }

    @Test func closingEndsTheTry() async throws {
        let harness = try await Self.parked()
        let (_, done) = Self.answer(harness.bridge)
        harness.bridge.close()
        #expect(await done.next() == true)
        #expect(!Self.answer(harness.bridge).0)
    }

    @Test func anAnswerLeavesLiveStoppedAndReconnectingTabsAlone() async throws {
        let (harness, open) = try await Base.liveController()
        #expect(!Self.answer(harness.bridge).0)
        open.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(!Self.answer(harness.bridge).0)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(harness.channel.opens.buffered.isEmpty)
        let (stopped, last) = try await Base.liveController()
        last.events(.ended(Base.detached, terminal: nil))
        #expect(stopped.bridge.snapshot.connection == .stopped(.released))
        #expect(!Self.answer(stopped.bridge).0)
        #expect(stopped.channel.opens.buffered.isEmpty)
    }

    // MARK: - Control

    @Test func anAnswerDoesNotTakeControlBack() async throws {
        let harness = try await Self.parked(listing: [RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")])
        #expect(Self.answer(harness.bridge).0)
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    /// Another client takes control between the list and the attach.
    @Test func aRefusedControllerObserves() async throws {
        let harness = try await Self.parked()
        #expect(Self.answer(harness.bridge).0)
        try await harness.nextOpen().events(.ended(.controlled, terminal: nil))
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    /// The user gave control up before the server went.
    @Test func aTabThatOnlyObservesGoesOnObserving() async throws {
        let (harness, first) = try await Base.liveController()
        harness.bridge.observeOnly()
        let observing = try await harness.nextOpen()
        observing.events(.frame(.replayEnd))
        withExtendedLifetime(first) {}
        harness.bridge.networkUnavailable()
        observing.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        // An observer attaches without asking first.
        try await harness.nextOpen().events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(Self.answer(harness.bridge).0)
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    /// The user chose Control while the server was away, perhaps hours ago.
    /// Try Again is a new choice, and does what it did.
    @Test(arguments: [true, false])
    func aTabThatWasNeverLiveAsksWhoHasControl(byAnswer: Bool) async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness()
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")], capabilities: RemoteTerminalBridgeFixtures.offered))
        let first = try await harness.start()
        harness.bridge.networkUnavailable()
        first.events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        harness.bridge.networkAvailable(trigger: .network)
        try await harness.nextOpen().events(.ended(RemoteTerminalBridgeFixtures.lost, terminal: nil))
        #expect(harness.bridge.waitsForServer)
        if byAnswer {
            #expect(Self.answer(harness.bridge).0)
        } else {
            harness.bridge.retryNow()
        }
        #expect(try await harness.nextOpen().role == (byAnswer ? .observer : .controller))
    }

    @Test func aTabHereThatHasControlKeepsIt() async throws {
        let controls = RemoteControlRegistry()
        let harness = try await Self.parked(controls: controls)
        let tabHere = FakeControlHolder(Base.claim("t1"))
        controls.register(tabHere)
        #expect(Self.answer(harness.bridge).0)
        #expect(try await harness.nextOpen().role == .observer)
        withExtendedLifetime(tabHere) {}
    }

    // MARK: - What became of the terminal

    @Test func anAnswerAfterARestartSaysThatTheTerminalIsGone() async throws {
        let harness = try await Self.parked(listing: [])
        let (starts, done) = Self.answer(harness.bridge)
        #expect(starts)
        #expect(await done.next() == true)
        #expect(harness.bridge.snapshot.connection == .stopped(.gone))
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(!harness.channel.calls.buffered.contains { $0.kind == "create" })
    }

    @Test func aTabWithoutASignInSaysSo() async throws {
        let harness = try await Self.parked()
        let needed = GatewayCallError.signInRequired(GatewaySignInNeeded(account: RemoteServerAnswerTests.account, serverName: "gordon", recent: false, appUnavailable: false))
        harness.channel.reply { _ in .failure(needed) }
        let (_, done) = Self.answer(harness.bridge)
        #expect(await done.next() == true)
        #expect(harness.bridge.snapshot.connection == .stopped(.unavailable(needed)))
    }

    @Test func anAnswerLeavesATabWithATrustProblemToItsOwnTries() async throws {
        let harness = try await Base.parkedUntrusted()
        #expect(await harness.clock.waitForSleepers(1))
        #expect(!harness.bridge.waitsForServer)
        #expect(!Self.answer(harness.bridge).0)
        #expect(harness.clock.pendingCount == 1)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func anEndedTabReadsItsOutputWhenTheServerAnswers() async throws {
        let harness = try await Ended.dropped(Ended.unreadable)
        // Not while a read is under way: that one may still succeed.
        #expect(!Self.answer(harness.bridge).0)
        await Ended.failTheReads(harness)
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        harness.channel.reply(Ended.readable)
        let (starts, done) = Self.answer(harness.bridge)
        #expect(starts)
        #expect(await done.next() == true)
        #expect(harness.sink.calls == [.unseenReplay(Ended.missed, from: 0)])
        #expect(harness.bridge.snapshot.endedOutput == .complete)
        #expect(!Self.answer(harness.bridge).0)
        #expect(Ended.reads(harness) == 4)
    }

    /// Asking every minute would change nothing.
    @Test func anOutputTheServerRefusesIsNotReadAgain() async throws {
        let refused = GatewayCallError.belfry(.http(status: 403, message: "not permitted"))
        let harness = try await Ended.dropped(Ended.answering(raw: { .failure(refused) }, status: { .failure(refused) }))
        await harness.bridge.pendingEndedOutput?.value
        #expect(harness.bridge.snapshot.endedOutput == .unavailable)
        #expect(!Self.answer(harness.bridge).0)
        #expect(Ended.reads(harness) == 1)
    }

    // MARK: - A Tab that listens

    @Test func aTabThatListenedHearsItsBellsAgain() async throws {
        let harness = Listening.Harness()
        let first = try await harness.listening("$ ")
        #expect(await harness.outcomes.next() == .live(.controller))
        await Self.park(harness.bridge, harness.channel, dropping: first)
        harness.serve([RemoteTerminalBridgeFixtures.info()])
        #expect(Self.answer(harness.bridge).0)
        let open = try await harness.nextOpen()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        #expect(open.since == 2)
        open.replay("", start: 2)
        #expect(harness.connection == .live(.controller))
        #expect(harness.bridge.takeAlerts().isEmpty)
        open.events(.frame(.output(Data("\u{07}".utf8))))
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(open.handle.sent.buffered.isEmpty, "no size, so nothing is redrawn")
        #expect(harness.sink.calls.isEmpty)
    }

    // MARK: - A Project's Tab without a terminal

    private static func parkedSlot() async throws -> RemoteSlotCreateTests.Harness {
        let harness = RemoteSlotCreateTests.Harness()
        harness.channel.inner.reply { _ in .failure(away) }
        harness.bridge.networkUnavailable()
        harness.start()
        try #require(await harness.states.next { $0.connection == .unreachable } != nil)
        await park(harness.bridge, harness.channel.inner, dropping: nil)
        while !harness.states.buffered.isEmpty { _ = await harness.states.next() }
        return harness
    }

    @Test func aParkedProjectTabLooksBeforeItCreates() async throws {
        let harness = try await Self.parkedSlot()
        defer { harness.bridge.close() }
        harness.serve([Base.slotInfo("mine")], capabilities: RemoteTerminalBridgeFixtures.offered)
        #expect(Self.answer(harness.bridge).0)
        let open = try #require(await harness.channel.inner.opens.next())
        #expect(open.ifUncontrolled)
        await harness.bridge.pendingAttach?.value
        harness.expectLive(on: open, "mine")
        #expect(harness.bridge.snapshot.slotResolution == .reconnected, "its command isn't typed again")
        #expect(harness.channel.createCount == 0)
    }

    @Test func aParkedProjectTabCreatesOnce() async throws {
        let harness = try await Self.parkedSlot()
        defer { harness.bridge.close() }
        harness.serve([])
        #expect(Self.answer(harness.bridge).0)
        try #require(await harness.channel.createStarted.next() == 1)
        // The server answers the next poll while the create is under way.
        #expect(!Self.answer(harness.bridge).0)
        harness.answerCreated()
        let open = try #require(await harness.channel.inner.opens.next())
        await harness.bridge.pendingAttach?.value
        harness.expectLive(on: open, "new1")
        #expect(harness.bridge.snapshot.slotResolution == .created)
        #expect(harness.channel.createCount == 1)
    }

    /// The create's answer is lost, the server goes and comes back: the
    /// terminal it made is found, and its command is typed once.
    @Test func aStartupCommandRunsOnceAcrossAnAnswer() async throws {
        let harness = try await Self.parkedSlot()
        defer { harness.bridge.close() }
        harness.serve([])
        #expect(Self.answer(harness.bridge).0)
        try #require(await harness.channel.createStarted.next() == 1)
        harness.channel.inner.reply { _ in .failure(Self.away) }
        harness.channel.answer(.failure(RemoteSlotCreateFixtures.noAnswer))
        let clock = harness.clock
        while harness.bridge.snapshot.connection == .unreachable, let next = await harness.states.next(), next.connection == .unreachable {}
        try #require(await clock.waitForSleepers(1))
        await Self.park(harness.bridge, harness.channel.inner, dropping: nil)
        harness.serve([Base.slotInfo("new1")], capabilities: RemoteTerminalBridgeFixtures.offered)
        #expect(Self.answer(harness.bridge).0)
        let open = try #require(await harness.channel.inner.opens.next())
        await harness.bridge.pendingAttach?.value
        harness.expectLive(on: open, "new1")
        #expect(harness.bridge.snapshot.slotResolution == .created)
        #expect(harness.channel.createCount == 1)
        #expect(harness.channel.inner.opens.buffered.isEmpty)
    }
}

/// How many Tabs try at once when their server answers (#1281).
@MainActor
struct RemoteReturnLineTests {
    private nonisolated final class Tab: RemoteReturner, @unchecked Sendable {
        private let lock = NSLock()
        private var isBack = false
        private var done: (@Sendable () -> Void)?
        private var count = 0
        let isOnScreen: Bool

        init(isOnScreen: Bool = false) { self.isOnScreen = isOnScreen }

        var tries: Int { lock.withLock { count } }
        var isTrying: Bool { lock.withLock { done != nil } }
        var waitsForServer: Bool { lock.withLock { !isBack && done == nil } }

        func serverAnswered(_ done: @escaping @Sendable () -> Void) -> Bool {
            lock.withLock {
                guard !isBack, self.done == nil else { return false }
                self.done = done
                count += 1
                return true
            }
        }

        func finish(isBack: Bool) {
            let next = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { done = nil }
                self.isBack = isBack
                return done
            }
            next?()
        }
    }

    private let line = RemoteReturnLine()

    /// The end of a try was queued on the main queue before this turn.
    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func tries(_ tabs: [Tab]) -> [Int] { tabs.map(\.tries) }

    @Test func thirtyTabsTryFourAtATime() async {
        let tabs = (0..<30).map { Tab(isOnScreen: $0 == 29) }
        line.serverAnswered(pin: "aa", tabs: tabs)
        #expect(tabs[29].isTrying, "one on screen is among the first")
        for left in stride(from: 30, to: 0, by: -1) {
            #expect(tabs.count(where: \.isTrying) == min(left, 4))
            tabs.first(where: \.isTrying)?.finish(isBack: true)
            // The server's next answer, while the line goes on.
            line.serverAnswered(pin: "aa", tabs: tabs)
            await mainTurn()
        }
        #expect(tries(tabs) == Array(repeating: 1, count: 30))
    }

    @Test func aTabThatFailedWaitsForTheNextAnswer() async {
        let tabs = [Tab(), Tab()]
        line.serverAnswered(pin: "aa", tabs: tabs)
        tabs[0].finish(isBack: false)
        await mainTurn()
        #expect(tries(tabs) == [1, 1])
        line.serverAnswered(pin: "aa", tabs: tabs)
        #expect(tries(tabs) == [2, 1])
    }

    /// One came back by itself, with the network or by Try Again, and one closed.
    @Test func aTabThatWaitsNoMoreIsPassedOver() async {
        var tabs = (0..<7).map { _ in Tab() }
        line.serverAnswered(pin: "aa", tabs: tabs)
        tabs[4].finish(isBack: true)
        tabs.remove(at: 5)
        tabs[0].finish(isBack: true)
        await mainTurn()
        #expect(tries(tabs) == [1, 1, 1, 1, 0, 1])
    }

    @Test func oneServerDoesNotHoldUpAnother() {
        let slow = (0..<5).map { _ in Tab() }
        let fast = [Tab()]
        line.serverAnswered(pin: "aa", tabs: slow)
        line.serverAnswered(pin: "bb", tabs: fast)
        #expect(tries(slow + fast) == [1, 1, 1, 1, 0, 1])
    }

    @Test func aClearedListEndsTheLine() async {
        let tabs = (0..<5).map { _ in Tab() }
        line.serverAnswered(pin: "aa", tabs: tabs)
        line.close()
        tabs[0].finish(isBack: true)
        await mainTurn()
        #expect(tries(tabs) == [1, 1, 1, 1, 0])
    }
}
