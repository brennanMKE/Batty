// HostClientSilentHelperTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import Darwin
import Foundation
import HostProtocol
import Testing

/// Answers no open by itself. The test answers each one, or lets it time out.
nonisolated final class SilentOpener: HostChannelOpening, @unchecked Sendable {
    struct Open: Sendable {
        let cancellation: ChannelOpenCancellation
        let complete: @Sendable (Int32?, HostChannelOpenFailure?) -> Void

        /// Hands over a socket and returns the helper's end.
        func connect() -> TestFrameClient {
            let (helper, fd) = TestFrameClient.pair()
            complete(fd, nil)
            return helper
        }

        func fail(_ reason: String = "no helper") {
            complete(nil, HostChannelOpenFailure(reason: reason))
        }

        func reject(peer: pid_t) {
            complete(nil, HostChannelOpenFailure(reason: "rejected", peerPID: peer, rejected: true))
        }
    }

    let opens = AsyncMailbox<Open>()
    private let lock = NSLock()
    private var count = 0

    var openCount: Int { lock.withLock { count } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        openReportingPeer(cancellation: ChannelOpenCancellation()) { completion($0, $1?.reason) }
    }

    func openReportingPeer(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        lock.withLock { count += 1 }
        opens.put(Open(cancellation: cancellation, complete: completion))
    }
}

/// A helper that takes the connection and never replies (#1110).
nonisolated struct HostClientSilentHelperTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))
    /// The client closed its socket, and sent nothing before that.
    private static func sawTheEnd(_ helper: TestFrameClient) async -> Bool {
        await helper.messages.next() == .some(nil)
    }

    private static let silence = "The terminal helper didn't answer."

    private struct Rig {
        let clock = TestClock()
        let attemptClock = TestClock()
        let opener = SilentOpener()
        let statuses = AsyncMailbox<HostClient.Status>()
        let client: HostClient

        init(retry: HostConnectRetryPolicy = .standard, ready: any HostReadySignaling = NoHostReadySignal(), recovery: FakeRecovery? = nil) {
            client = HostClient(opener: opener, clock: clock, attemptClock: attemptClock, helloTimeout: 5, protocolVersion: HostProtocolVersion.current, retry: retry, ready: ready, recovery: recovery)
            client.observeStatus { [statuses] in statuses.put($0) }
        }

        func settle() { client.queue.sync {} }

        /// The attempt that is under way gets no answer. Both clocks move by
        /// the 5 s it takes.
        func timeOut() async {
            #expect(await attemptClock.waitForSleepers(1))
            await clock.advance(by: .seconds(5))
            #expect(await attemptClock.advance(by: .seconds(5)) == 1)
        }

        func waitOutTheDelay(_ delay: Duration) async {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: delay) == 1)
        }

        /// Four attempts without an answer: the whole first budget.
        func runOutTheBudget() async {
            for delay in [Duration.milliseconds(250), .milliseconds(500), .seconds(1)] {
                _ = await opener.opens.next()
                await timeOut()
                await waitOutTheDelay(delay)
            }
            _ = await opener.opens.next()
            await timeOut()
        }

        func becameUnavailable() async -> HostClient.Status? {
            await statuses.next { if case .unavailable = $0 { true } else { false } }
        }

        func becameConnected() async -> Bool {
            await statuses.next { if case .connected = $0 { true } else { false } } != nil
        }
    }

    @Test func aHelperThatNeverAnswersTheOpenIsGivenUp() async {
        let rig = Rig()
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        rig.client.start()
        rig.client.listSessions { lists.put($0) }
        rig.client.send(.listSessions) { failed.put(true) }
        await rig.runOutTheBudget()
        #expect(await rig.becameUnavailable() == .unavailable(Self.silence))
        #expect(await lists.next() == .some(nil))
        #expect(await failed.next() == true)
        #expect(rig.opener.openCount == 4)
        #expect(rig.clock.uptime == .milliseconds(21750))
        #expect(rig.clock.pendingCount == 0)
        #expect(rig.attemptClock.pendingCount == 0)
    }

    /// One limit for the attempt: 3 s for the open leave 2 s for the hello.
    @Test func theLimitCoversTheHelloToo() async {
        let rig = Rig()
        rig.client.start()
        guard let open = await rig.opener.opens.next() else { return }
        #expect(await rig.attemptClock.waitForSleepers(1))
        await rig.attemptClock.advance(by: .seconds(3))
        let helper = open.connect()
        guard case .hello? = await helper.next() else {
            Issue.record("no hello")
            return
        }
        #expect(rig.attemptClock.pendingCount == 1)
        #expect(await rig.attemptClock.advance(by: .seconds(2)) == 1)
        #expect(await Self.sawTheEnd(helper))
        #expect(await rig.clock.waitForSleepers(1))
        #expect(rig.client.currentStatus == .connecting)
    }

    @Test func aSilentAttemptIsRetriedOnTheUsualDelays() async {
        let rig = Rig()
        rig.client.start()
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        #expect(await rig.clock.waitForSleepers(1))
        #expect(await rig.clock.advance(by: .milliseconds(249)) == 0)
        #expect(await rig.clock.advance(by: .milliseconds(1)) == 1)
        guard let helper = await rig.opener.opens.next()?.connect(), case .hello? = await helper.next() else {
            Issue.record("no second attempt")
            return
        }
        helper.send(Self.ack)
        #expect(await rig.becameConnected())
        helper.close()
    }

    @Test func aReplyAfterTheLimitHasItsSocketClosed() async {
        let rig = Rig()
        rig.client.start()
        guard let late = await rig.opener.opens.next() else { return }
        await rig.timeOut()
        #expect(await rig.clock.waitForSleepers(1))
        let helper = late.connect()
        #expect(await Self.sawTheEnd(helper))
        #expect(rig.client.currentStatus == .connecting)
    }

    @Test func aReplyAfterTheLastAttemptIsNotAdopted() async {
        let rig = Rig(retry: .none)
        rig.client.start()
        guard let late = await rig.opener.opens.next() else { return }
        await rig.timeOut()
        #expect(await rig.becameUnavailable() != nil)
        let helper = late.connect()
        #expect(await Self.sawTheEnd(helper))
        rig.settle()
        #expect(rig.client.currentStatus == .unavailable(Self.silence))
    }

    @Test func theLimitCancelsTheOpen() async {
        let rig = Rig()
        rig.client.start()
        guard let open = await rig.opener.opens.next() else { return }
        let cancelled = AsyncMailbox<Bool>()
        open.cancellation.onCancel { cancelled.put(true) }
        rig.settle()
        #expect(cancelled.buffered.isEmpty)
        await rig.timeOut()
        #expect(await cancelled.next() == true)
    }

    @Test func anAnswerInTimeCancelsTheLimit() async {
        let rig = Rig()
        rig.client.start()
        guard let open = await rig.opener.opens.next() else { return }
        #expect(await rig.attemptClock.waitForSleepers(1))
        let helper = open.connect()
        _ = await helper.next()
        helper.send(Self.ack)
        #expect(await rig.becameConnected())
        #expect(rig.attemptClock.pendingCount == 0)
        #expect(await rig.attemptClock.advance(by: .seconds(60)) == 0)
        rig.settle()
        #expect(rig.client.helperPID == 4242)
        helper.close()
    }

    @Test func sleepDoesNotUseUpTheAttemptLimit() async {
        let rig = Rig()
        rig.client.start()
        _ = await rig.opener.opens.next()
        #expect(await rig.attemptClock.waitForSleepers(1))
        #expect(await rig.attemptClock.sleepMac(for: .seconds(3600)) == 1)
        // The limit sleeps again, for the 5 s of uptime that are left.
        #expect(await rig.attemptClock.waitForSleepers(1))
        rig.settle()
        #expect(rig.client.currentStatus == .connecting)
        #expect(rig.opener.openCount == 1)
        #expect(rig.clock.pendingCount == 0)
        #expect(await rig.attemptClock.advance(by: .seconds(5)) == 1)
        #expect(await rig.clock.waitForSleepers(1))
    }

    @Test func aSilentHelperIsReportedAsUnresponsive() async {
        let recovery = FakeRecovery()
        let rig = Rig(recovery: recovery)
        rig.client.start()
        await rig.runOutTheBudget()
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .unresponsive)
        #expect(failure.rejectedPeers.isEmpty)
        recovery.complete(false)
        #expect(await rig.becameUnavailable() == .unavailable(Self.silence))
    }

    @Test func aRejectionBeatsSilence() async {
        let recovery = FakeRecovery()
        let rig = Rig(recovery: recovery)
        rig.client.start()
        await rig.opener.opens.next()?.reject(peer: 82523)
        await rig.waitOutTheDelay(.milliseconds(250))
        for delay in [Duration.milliseconds(500), .seconds(1), .seconds(2)] {
            _ = await rig.opener.opens.next()
            await rig.timeOut()
            await rig.waitOutTheDelay(delay)
        }
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers == [82523])
        recovery.complete(false)
    }

    /// The helper in use was lost, so it may still hold every program: also a
    /// rejection that would be final otherwise replaces nothing.
    @Test func afterALossNothingIsReplaced() async {
        let recovery = FakeRecovery(atOnce: true)
        let rig = Rig(retry: HostConnectRetryPolicy(delays: [1], bound: 0.5), recovery: recovery)
        rig.client.start()
        guard let helper = await rig.opener.opens.next()?.connect() else { return }
        _ = await helper.next()
        helper.send(Self.ack)
        #expect(await rig.becameConnected())
        helper.close()
        #expect(await rig.becameUnavailable() != nil)
        rig.client.start()
        await rig.opener.opens.next()?.reject(peer: 82523)
        #expect(await rig.becameUnavailable() == .unavailable("rejected"))
        #expect(recovery.callCount == 0)
    }

    @Test func afterASilentCycleTheNextOneIsASingleAttempt() async {
        let rig = Rig()
        rig.client.start()
        await rig.runOutTheBudget()
        #expect(await rig.becameUnavailable() != nil)
        rig.client.start()
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        #expect(await rig.becameUnavailable() != nil)
        #expect(rig.opener.openCount == 5)
        #expect(rig.clock.pendingCount == 0)
    }

    @Test func aConnectionRestoresTheFullBudget() async {
        let rig = Rig()
        rig.client.start()
        await rig.runOutTheBudget()
        #expect(await rig.becameUnavailable() != nil)
        rig.client.start()
        guard let helper = await rig.opener.opens.next()?.connect() else { return }
        _ = await helper.next()
        helper.send(Self.ack)
        #expect(await rig.becameConnected())
        helper.close()
        #expect(await rig.becameUnavailable() != nil)
        // The heartbeat's sleep ended with the connection.
        rig.settle()
        rig.client.start()
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        await rig.waitOutTheDelay(.milliseconds(250))
        #expect(await rig.opener.opens.next() != nil)
    }

    /// A helper that is slow to start posts that it is ready, also when only
    /// one attempt is allowed.
    @Test func readyDuringASingleAttemptRetriesOnce() async {
        let ready = ManualHostReadySignal()
        let rig = Rig(ready: ready)
        rig.client.start()
        await rig.runOutTheBudget()
        #expect(await rig.becameUnavailable() != nil)
        rig.client.start()
        _ = await rig.opener.opens.next()
        ready.fire()
        rig.settle()
        await rig.timeOut()
        #expect(await rig.opener.opens.next() != nil)
        #expect(rig.client.currentStatus == .connecting)
    }

    @Test func delayedHandlersRunOnceAndNeverAfterConnecting() async {
        let rig = Rig()
        let early = UUID()
        let late = UUID()
        let told = AsyncMailbox<UUID>()
        // Before the client starts, as for Tabs built from the layout.
        rig.client.whenDelayed(early) { told.put(early) }
        rig.client.start()
        _ = await rig.opener.opens.next()
        rig.settle()
        #expect(told.buffered.isEmpty)
        await rig.timeOut()
        #expect(await told.next() == early)
        rig.client.whenDelayed(late) { told.put(late) }
        #expect(await told.next() == late)
        await rig.waitOutTheDelay(.milliseconds(250))
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        await rig.waitOutTheDelay(.milliseconds(500))
        guard let helper = await rig.opener.opens.next()?.connect() else { return }
        _ = await helper.next()
        helper.send(Self.ack)
        #expect(await rig.becameConnected())
        rig.client.whenDelayed(UUID()) { told.put(early) }
        rig.settle()
        #expect(told.buffered.isEmpty)
        helper.close()
    }

    /// A quick failure isn't a delay, and a Tab that falls back at once shows
    /// only that.
    @Test func noDelayIsReportedWhenNothingFollows() async {
        let rig = Rig(retry: .none)
        let told = AsyncMailbox<Bool>()
        rig.client.whenDelayed(UUID()) { told.put(true) }
        rig.client.start()
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        #expect(await rig.becameUnavailable() != nil)
        #expect(told.buffered.isEmpty)
    }

    /// From the client to the surface: a restored Tab says that it waits,
    /// then gets a shell inside Batty.
    @Test func aRestoredTabWaitsVisiblyThenFallsBack() async {
        let rig = Rig()
        let sink = FakeSurfaceSink()
        let local = FakeTransport()
        let id = UUID()
        let bridge = HostTerminalBridge(tabID: id, inputs: HostClientTests.inputs, transport: HostSocketTransport(client: rig.client, restoredSessionID: id), mode: .restore, fallback: { local })
        bridge.setSink(sink)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        let waiting = AsyncMailbox<Bool>()
        rig.client.whenDelayed(id) { [weak bridge] in
            bridge?.showWaiting()
            waiting.put(true)
        }
        let resolved = AsyncMailbox<Bool>()
        rig.client.start()
        rig.client.listSessions { list in
            #expect(list == nil)
            bridge.resolveRestore(.fresh)
            resolved.put(true)
        }
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        #expect(await waiting.next() == true)
        #expect(sink.calls == [.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.waitingMessage))])
        await rig.waitOutTheDelay(.milliseconds(250))
        for delay in [Duration.milliseconds(500), .seconds(1)] {
            _ = await rig.opener.opens.next()
            await rig.timeOut()
            await rig.waitOutTheDelay(delay)
        }
        _ = await rig.opener.opens.next()
        await rig.timeOut()
        #expect(await resolved.next() == true)
        // The create's failure follows on the client's queue.
        rig.settle()
        #expect(bridge.isOnFallback)
        #expect(sink.calls.suffix(2) == [
            .receive(Data("\u{1B}[H\u{1B}[J".utf8)),
            .receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.restoredFallbackMessage)),
        ])
    }
}

nonisolated struct ChannelOpenCancellationTests {
    @Test func theHandlerRunsOnceWhicheverComesFirst() {
        let count = NudgeCounter()
        let before = ChannelOpenCancellation()
        before.onCancel { count.nudge() }
        before.cancel()
        before.cancel()
        #expect(count.value == 1)
        let after = ChannelOpenCancellation()
        after.cancel()
        after.onCancel { count.nudge() }
        #expect(count.value == 2)
    }
}
