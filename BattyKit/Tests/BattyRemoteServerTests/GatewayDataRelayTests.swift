// GatewayDataRelayTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyGatewayCore
@testable import BattyKitTestSupport
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import Testing

/// A real `GatewayService` and `GatewayClient` over a socket pair, with
/// scripted Belfry data connections behind the gateway's data hub.
nonisolated struct GatewayDataRelayTests {
    private struct Subscribed {
        var handle: GatewayDataHandle
        var events: AsyncMailbox<GatewayDataEvent>
        var id: UInt64 { handle.subscriptionID }
    }

    static func counter(_ source: String) -> DataOpen {
        CounterDataService.open(source: source)
    }

    static let opened = DataOpened(service: "counter", version: 1)

    private func subscribe(_ harness: RelayHarness, _ open: DataOpen = counter("a"), target: GatewayServerTarget = RelayHarness.target,
                           paused: Bool = false) -> Subscribed {
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: target, open: open, paused: paused) { events.put($0) }
        return Subscribed(handle: handle, events: events)
    }

    private func snapshot(_ subscribed: Subscribed, seq: UInt64, _ json: String) -> GatewayDataEvent {
        .payload(GatewayDataPayload(subscriptionID: subscribed.id, kind: .snapshot, seq: seq, json: Data(json.utf8)))
    }

    /// Opens one subscription and returns it with its link and Belfry subscription, after `opened`.
    private func openLive(_ harness: RelayHarness, _ open: DataOpen = counter("a")) async throws -> (Subscribed, FakeBelfryDataLink, FakeBelfryDataSubscription) {
        let subscribed = subscribe(harness, open)
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: link.epoch))
        return (subscribed, link, belfry)
    }

    private func ended(_ events: AsyncMailbox<GatewayDataEvent>) async -> GatewayDataEnded.Reason? {
        guard case .ended(let reason)? = await events.next(where: { if case .ended = $0 { true } else { false } }) else { return nil }
        return reason
    }

    private func interrupted(_ events: AsyncMailbox<GatewayDataEvent>) async -> GatewayDataInterrupted? {
        guard case .interrupted(let value)? = await events.next(where: { if case .interrupted = $0 { true } else { false } }) else { return nil }
        return value
    }

    @Test func openDeliversOpenedThenTheSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        #expect(belfry.open == Self.counter("a"))
        #expect(link.epoch == "e1")
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == snapshot(subscribed, seq: 1, "{\"n\":1}"))
        harness.client.stop()
    }

    @Test func pauseStopsDeliveryAndResumeDeliversOneFreshSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == snapshot(subscribed, seq: 1, "{\"n\":1}"))
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        // A payload already on its way while paused is not delivered.
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await belfry.pulls.next(where: { $0 >= 3 }) != nil)
        subscribed.handle.resume()
        #expect(await belfry.resumes.next() == 1)
        belfry.snapshot(seq: 3, "{\"n\":3}")
        #expect(await subscribed.events.next() == snapshot(subscribed, seq: 3, "{\"n\":3}"))
        harness.client.stop()
    }

    // MARK: - A server that stops answering (#0921)

    /// Lets time pass for the questions; returns once their timer is set again.
    private func pass(_ harness: RelayHarness, _ seconds: Int) async throws {
        try #require(await harness.livenessClock.waitForSleepers(1))
        await harness.livenessClock.advance(by: .seconds(seconds))
    }

    /// Waits out the backoff, and returns the connection that is opened then.
    private func reopened(_ harness: RelayHarness, after seconds: Int = 1) async throws -> FakeBelfryDataLink {
        try #require(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(seconds)) == 1)
        return try #require(await harness.fake.dataLinks.next())
    }

    @Test func aSilentDataConnectionIsReplacedByOne() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.pinger.hold()
        try await pass(harness, 15)
        #expect(await link.pinger.pings.next() == 1)
        try await pass(harness, 9)
        try #require(await harness.livenessClock.waitForSleepers(1))
        #expect(!link.isClosed)
        try await pass(harness, 1)
        #expect(await interrupted(subscribed.events)?.retrying == true)
        #expect(link.isClosed)
        #expect(link.pinger.openCount == 0)
        let next = try await reopened(harness)
        _ = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(harness.fake.dataLinkOpenCount == 2)
        harness.client.stop()
    }

    @Test func aDataConnectionThatAnswersIsLeftAlone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        for round in 1...6 {
            try await pass(harness, 15)
            #expect(await link.pinger.pings.next() == round)
        }
        #expect(!link.isClosed)
        #expect(subscribed.events.buffered.isEmpty)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func aFrozenServerNeverGetsTwoOpensAtOnce() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        #expect(await harness.fake.dataLinkOpens.next() == 1)
        link.pinger.hold()
        let gate = TestTeardownReapGate()
        defer { gate.open() }
        harness.fake.holdNextLink(at: gate)
        for seconds in [15, 10] { try await pass(harness, seconds) }
        #expect(await interrupted(subscribed.events)?.retrying == true)
        try #require(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        #expect(await harness.fake.dataLinkOpens.next() == 2)
        #expect(await gate.waitForParkedWaiter())
        for _ in 0..<3 { _ = try await harness.call(.networkChanged(online: true)).get() }
        #expect(harness.fake.dataLinkOpenCount == 2)
        gate.open()
        #expect(await harness.fake.dataLinkOpens.next() == 3)
        #expect(await subscribed.events.next(where: { if case .opened = $0 { true } else { false } }) != nil)
        #expect(harness.fake.dataLinkOpenCount == 3)
        harness.client.stop()
    }

    /// A large snapshot on a slow link holds the pong back every time. The limit grows until it fits.
    @Test func aConnectionClosedForNothingGetsLongerTheNextTime() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, first, _) = try await openLive(harness)
        first.pinger.hold()
        for seconds in [15, 10] { try await pass(harness, seconds) }
        #expect(await interrupted(subscribed.events) != nil)
        let second = try await reopened(harness)
        second.pinger.hold()
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        try await pass(harness, 15)
        #expect(await second.pinger.pings.next() == 1)
        // The next round comes on the way, and asks nothing while the ping is open.
        for seconds in [10, 5, 4] { try await pass(harness, seconds) }
        try #require(await harness.livenessClock.waitForSleepers(1))
        #expect(!second.isClosed)
        try await pass(harness, 1)
        #expect(await second.closed.next() == true)
        harness.client.stop()
    }

    @Test func theLimitDoublesUpToAPoint() {
        #expect((0...6).map { GatewayDataHub.silenceLimit(losses: $0) } == [10, 20, 40, 80, 160, 160, 160].map { .seconds($0) })
    }

    /// Nobody looks at it, so it isn't replaced.
    @Test func aSilentConnectionOfHiddenViewsIsOnlyClosed() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        link.pinger.hold()
        for seconds in [15, 10] { try await pass(harness, seconds) }
        #expect(await interrupted(subscribed.events)?.retrying == false)
        #expect(link.isClosed)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.livenessClock.pendingCount == 0)
        subscribed.handle.resume()
        #expect(await harness.fake.dataLinks.next()?.isClosed == false)
        harness.client.stop()
    }

    @Test func closeClosesTheBelfrySubscription() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.close()
        #expect(await belfry.closes.next() == 1)
        #expect(!link.isClosed)
        #expect(subscribed.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func twoSubscribersShareOneBelfrySubscription() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        let second = subscribe(harness)
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await first.events.next() == snapshot(first, seq: 1, "{\"n\":1}"))
        #expect(await second.events.next() == snapshot(second, seq: 1, "{\"n\":1}"))
        #expect(link.openedCount == 1)
        harness.client.stop()
    }

    @Test func sharedSubscriptionPausesBelfryOnlyWhenEverySubscriberIsPaused() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        let second = subscribe(harness)
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        first.handle.pause()
        // Belfry calls on a connection go out in order: once this open arrives, a pause would have too.
        let other = subscribe(harness, Self.counter("b"))
        _ = try #require(await link.opens.next())
        #expect(await other.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(belfry.pauseCount == 0)
        second.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        first.handle.resume()
        #expect(await belfry.resumes.next() == 1)
        harness.client.stop()
    }

    @Test func resumingOneOfTwoWhileTheOtherIsLiveGetsTheLatestSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, _, belfry) = try await openLive(harness)
        let second = subscribe(harness)
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        first.handle.pause()
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await second.events.next() == snapshot(second, seq: 1, "{\"n\":1}"))
        first.handle.resume()
        #expect(await first.events.next() == snapshot(first, seq: 1, "{\"n\":1}"))
        #expect(belfry.resumeCount == 0)
        #expect(belfry.pauseCount == 0)
        harness.client.stop()
    }

    @Test func aJoiningSubscriberGetsOpenedAndTheLatestSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        belfry.snapshot(seq: 4, "{\"n\":4}")
        #expect(await first.events.next() == snapshot(first, seq: 4, "{\"n\":4}"))
        let second = subscribe(harness)
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(await second.events.next() == snapshot(second, seq: 4, "{\"n\":4}"))
        #expect(link.openedCount == 1)
        harness.client.stop()
    }

    @Test func differentParamsOpenSeparateSubscriptions() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, first) = try await openLive(harness, Self.counter("a"))
        let other = subscribe(harness, Self.counter("b"))
        let second = try #require(await link.opens.next())
        #expect(await other.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(first.open != second.open)
        #expect(link.openedCount == 2)
        harness.client.stop()
    }

    @Test func subscriptionsToOneServerShareOneConnection() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, _) = try await openLive(harness, Self.counter("a"))
        let other = subscribe(harness, DataOpen(service: "git", version: 1, topic: "status"))
        _ = try #require(await link.opens.next())
        #expect(await other.events.next() == .opened(DataOpened(service: "git", version: 1), epoch: "e1"))
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func connectionLingersThirtySecondsAfterTheLastClose() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        first.handle.close()
        #expect(await belfry.closes.next() == 1)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(29)) == 0)
        #expect(!link.isClosed)
        // Reopened inside the window: the same connection.
        let second = subscribe(harness)
        _ = try #require(await link.opens.next())
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(harness.fake.dataLinkOpenCount == 1)
        #expect(harness.dataClock.pendingCount == 0)
        second.handle.close()
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(30)) == 1)
        #expect(await link.closed.next() == true)
        harness.client.stop()
    }

    @Test func refusedOpenReachesTheAppWithItsCode() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: DataError(code: .notPermitted, message: "this device may not use counter/1"))
        harness.fake.queueLink(link)
        try await harness.connect()
        let subscribed = subscribe(harness)
        #expect(await ended(subscribed.events) == .refused(DataError(code: .notPermitted, message: "this device may not use counter/1")))
        harness.client.stop()
    }

    @Test func localSubscriptionCapRefusesWithoutSendingTheOpen() async throws {
        let harness = try RelayHarness()
        var limits = DataLimits.standard
        limits.subscriptionsPerConnection = 1
        harness.fake.queueLink(FakeBelfryDataLink(limits: limits))
        try await harness.connect()
        let (_, link, _) = try await openLive(harness)
        let second = subscribe(harness, Self.counter("b"))
        guard case .refused(let error)? = await ended(second.events) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(error.code == .limit)
        #expect(error.reason == DataErrorReason.perConnectionSubscriptions)
        #expect(link.openedCount == 1)
        harness.client.stop()
    }

    @Test func serverEndedSubscriptionReachesTheApp() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        belfry.finish(throwing: BelfryDataError.ended(DataEnded(reason: .targetEnded)))
        #expect(await ended(subscribed.events) == .ended(DataEnded(reason: .targetEnded)))
        harness.client.stop()
    }

    @Test func droppedConnectionBacksOffThenResubscribes() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.failed(code: nil, reason: "lost"))
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(interruption.attempt == 1)
        #expect(interruption.retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .milliseconds(999)) == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
        let next = try #require(await harness.fake.dataLinks.next())
        _ = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        harness.client.stop()
    }

    @Test func handOffReconnectsAndDropsFramesFromTheOldEpoch() async throws {
        let harness = try RelayHarness()
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e1"))
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e2"))
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.restarting(reason: "server restarting"))
        #expect(try #require(await interrupted(subscribed.events)).retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        await harness.dataClock.advance(by: .seconds(1))
        let next = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e2"))
        belfry.snapshot(seq: 1, "{\"n\":1}", epoch: "e1")
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await subscribed.events.next() == snapshot(subscribed, seq: 2, "{\"n\":2}"))
        harness.client.stop()
    }

    @Test func failedConnectsBackOffOnTheScheduleAndNeverLoop() async throws {
        let harness = try RelayHarness()
        for _ in 0..<8 { harness.fake.failNextLink(with: URLError(.cannotConnectToHost)) }
        try await harness.connect()
        let subscribed = subscribe(harness)
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)]
        for (index, delay) in delays.enumerated() {
            let attempt = index + 1
            let interruption = try #require(await interrupted(subscribed.events))
            #expect(interruption.attempt == attempt)
            #expect(await harness.dataClock.waitForSleepers(1))
            #expect(harness.dataClock.pendingCount == 1)
            #expect(harness.fake.dataLinkOpenCount == attempt)
            #expect(await harness.dataClock.advance(by: delay - .milliseconds(1)) == 0)
            #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
        }
        #expect(try #require(await interrupted(subscribed.events)).attempt == 8)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(harness.fake.dataLinkOpenCount == 8)
        harness.client.stop()
    }

    // MARK: - A server that refuses this Mac's certificate (#1290)

    private static let lost = GatewayCallError(URLError(.networkConnectionLost))

    /// The view's interruption, and its next try.
    private func refusedTry(_ harness: RelayHarness, _ subscribed: Subscribed, delay: Duration) async throws -> GatewayCallError {
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(interruption.retrying)
        try #require(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: delay) == 1)
        return interruption.error
    }

    /// The server answers between two drops, so neither is a refusal.
    @Test func aRefusedDataConnectionIsRetried() async throws {
        let harness = try RelayHarness()
        for _ in 0..<2 { harness.fake.failNextLink(with: GatewayRelayTests.deviceRefusal) }
        try await harness.connect()
        let subscribed = subscribe(harness)
        for delay in [1, 2] {
            try await harness.passConfirmPause()
            #expect(try await refusedTry(harness, subscribed, delay: .seconds(delay)) == Self.lost)
        }
        _ = try await nextLive(harness, subscribed)
        harness.client.stop()
    }

    /// And never the end: the view is back after a new pairing.
    @Test func aConfirmedRefusalIsNamedAndRetried() async throws {
        let harness = try RelayHarness()
        for _ in 0..<2 { harness.fake.failNextLink(with: GatewayRelayTests.deviceRefusal) }
        try await harness.connect()
        harness.fake.fail(with: GatewayRelayTests.deviceRefusal)
        let subscribed = subscribe(harness)
        for delay in [1, 2] {
            try await harness.passConfirmPause()
            #expect(try await refusedTry(harness, subscribed, delay: .seconds(delay)) == GatewayCallCodingFixtures.deviceRefused())
        }
        _ = try await nextLive(harness, subscribed)
        harness.client.stop()
    }

    /// Without a network nothing says that anymore, also when the network went during the pause.
    @Test(arguments: [true, false])
    func goingOfflineTakesTheRefusalBack(duringThePause: Bool) async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: GatewayRelayTests.deviceRefusal)
        try await harness.connect()
        harness.fake.fail(with: GatewayRelayTests.deviceRefusal)
        let subscribed = subscribe(harness)
        try #require(await harness.dataClock.waitForSleepers(1))
        if duringThePause {
            _ = await harness.call(.networkChanged(online: false))
            try await harness.passConfirmPause()
        } else {
            try await harness.passConfirmPause()
            #expect(try #require(await interrupted(subscribed.events)).error == GatewayCallCodingFixtures.deviceRefused())
            _ = await harness.call(.networkChanged(online: false))
        }
        let offline = try #require(await interrupted(subscribed.events))
        #expect(offline.error == GatewayCallError(URLError(.notConnectedToInternet)))
        #expect(!offline.retrying)
        harness.client.stop()
    }

    /// Takes the next connection and its Belfry subscription, after `opened`.
    private func nextLive(_ harness: RelayHarness, _ subscribed: Subscribed) async throws -> (FakeBelfryDataLink, FakeBelfryDataSubscription) {
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: link.epoch))
        return (link, belfry)
    }

    /// Sends one snapshot and waits until the subscriber has it, so the hub has seen it.
    private func deliver(_ belfry: FakeBelfryDataSubscription, to subscribed: Subscribed) async {
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == snapshot(subscribed, seq: 1, "{\"n\":1}"))
    }

    /// Drops `link` and checks the interruption's attempt and the retry delay, then lets the retry run.
    private func drop(_ link: FakeBelfryDataLink, _ harness: RelayHarness, _ subscribed: Subscribed, attempt: Int, delay: Duration) async throws {
        link.end(.failed(code: nil, reason: "lost"))
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(interruption.attempt == attempt)
        #expect(interruption.retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(harness.dataClock.pendingCount == 1)
        #expect(await harness.dataClock.advance(by: delay - .milliseconds(1)) == 0)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
    }

    @Test func connectionsDroppedAtOnceBackOffOnTheSchedule() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        var (subscribed, link, belfry) = try await openLive(harness)
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
        for (index, delay) in delays.enumerated() {
            if index > 0 { (link, belfry) = try await nextLive(harness, subscribed) }
            await deliver(belfry, to: subscribed)
            try await drop(link, harness, subscribed, attempt: index + 1, delay: delay)
        }
        harness.client.stop()
    }

    @Test func healthyConnectionResetsTheBackoff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        var (subscribed, link, belfry) = try await openLive(harness)
        try await drop(link, harness, subscribed, attempt: 1, delay: .seconds(1))
        (link, belfry) = try await nextLive(harness, subscribed)
        try await drop(link, harness, subscribed, attempt: 2, delay: .seconds(2))
        (link, belfry) = try await nextLive(harness, subscribed)
        #expect(await harness.dataClock.advance(by: GatewayDataBackoff.healthyAfter) == 0)
        await deliver(belfry, to: subscribed)
        try await drop(link, harness, subscribed, attempt: 1, delay: .seconds(1))
        harness.client.stop()
    }

    @Test func connectionDroppedJustBeforeTheHealthyWindowKeepsBackingOff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        var (subscribed, link, belfry) = try await openLive(harness)
        try await drop(link, harness, subscribed, attempt: 1, delay: .seconds(1))
        (link, belfry) = try await nextLive(harness, subscribed)
        await deliver(belfry, to: subscribed)
        #expect(await harness.dataClock.advance(by: GatewayDataBackoff.healthyAfter - .milliseconds(1)) == 0)
        try await drop(link, harness, subscribed, attempt: 2, delay: .seconds(2))
        harness.client.stop()
    }

    @Test func connectionUpLongWithoutAPayloadKeepsBackingOff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        var (subscribed, link, _) = try await openLive(harness)
        try await drop(link, harness, subscribed, attempt: 1, delay: .seconds(1))
        (link, _) = try await nextLive(harness, subscribed)
        #expect(await harness.dataClock.advance(by: GatewayDataBackoff.healthyAfter + .seconds(1)) == 0)
        try await drop(link, harness, subscribed, attempt: 2, delay: .seconds(2))
        harness.client.stop()
    }

    @Test func policyEndStopsWithoutRetry() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.policy(reason: "this device is not paired"))
        #expect(await ended(subscribed.events) == .disconnected(.policy(reason: "this device is not paired")))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    // MARK: - Policy closes that pass (#1225)

    private static let busy = BelfryDataConnectionEnd.policy(reason: "this device already has 2 data connections")

    /// The next interruption; a view that ended instead fails the test at once.
    private func waiting(_ subscribed: Subscribed) async throws -> GatewayDataInterrupted {
        let event = await subscribed.events.next {
            switch $0 {
            case .interrupted, .ended: true
            default: false
            }
        }
        var interruption: GatewayDataInterrupted?
        if case .interrupted(let value)? = event { interruption = value }
        return try #require(interruption, "expected the view to wait, got \(String(describing: event))")
    }

    /// Lets the one scheduled wait run out, checking that it lasts exactly `delay`.
    private func runWait(_ harness: RelayHarness, _ delay: Duration) async throws {
        try #require(await harness.dataClock.waitForSleepers(1))
        #expect(harness.dataClock.pendingCount == 1)
        #expect(await harness.dataClock.advance(by: delay - .milliseconds(1)) == 0)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
    }

    /// A data request answers from the hub's queue, so every message sent before it was handled.
    private func settle(_ harness: RelayHarness) async {
        #expect(await harness.call(.dataRequest(subscriptionID: 999, DataRequest(name: "echo"))) == .failure(.dataSubscriptionNotLive))
    }

    @Test func aThirdRefusalKeepsBackingOff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, _) = try await openLive(harness, Self.counter("a"))
        var views = [first]
        for source in ["b", "c"] {
            let view = subscribe(harness, Self.counter(source))
            _ = try #require(await link.opens.next())
            #expect(await view.events.next() == .opened(Self.opened, epoch: "e1"))
            views.append(view)
        }
        for _ in 0..<3 { harness.fake.failNextLink(with: BelfryDataError.disconnected(Self.busy)) }
        link.end(.failed(code: nil, reason: "lost"))
        for (index, delay) in [Duration.seconds(1), .seconds(2), .seconds(4), .seconds(8)].enumerated() {
            for view in views {
                let interruption = try await waiting(view)
                #expect(interruption.attempt == index + 1)
                #expect(interruption.retrying)
            }
            #expect(harness.fake.dataLinkOpenCount == index + 1)
            try await runWait(harness, delay)
        }
        let next = try #require(await harness.fake.dataLinks.next())
        for _ in views { _ = try #require(await next.opens.next()) }
        for view in views { #expect(await view.events.next() == .opened(Self.opened, epoch: "e1")) }
        #expect(harness.fake.dataLinkOpenCount == 5)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test(arguments: ["something new", ""])
    func anUnknownPolicyReasonIsRetried(reason: String) async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: BelfryDataError.disconnected(.policy(reason: reason)))
        try await harness.connect()
        let subscribed = subscribe(harness)
        let interruption = try await waiting(subscribed)
        #expect(interruption.error == .transport(domain: BelfryPolicyClose.dataConnectionDomain, code: BelfryCloseCode.policy, message: reason))
        #expect(interruption.attempt == 1)
        #expect(interruption.retrying)
        try await runWait(harness, .seconds(1))
        _ = try await nextLive(harness, subscribed)
        harness.client.stop()
    }

    /// Belfry may close the oldest connection for a new one, instead of refusing the new one.
    @Test func aLiveConnectionClosedToMakeRoomReconnects() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(Self.busy)
        #expect(try await waiting(subscribed).retrying)
        try await runWait(harness, .seconds(1))
        _ = try await nextLive(harness, subscribed)
        #expect(harness.fake.dataLinkOpenCount == 2)
        harness.client.stop()
    }

    @Test func wakeEndsTheWaitForDeadConnections() async throws {
        let harness = try RelayHarness()
        for _ in 0..<3 { harness.fake.failNextLink(with: BelfryDataError.disconnected(Self.busy)) }
        try await harness.connect()
        let subscribed = subscribe(harness)
        #expect(try await waiting(subscribed).attempt == 1)
        try await runWait(harness, .seconds(1))
        #expect(try await waiting(subscribed).attempt == 2)
        try #require(await harness.dataClock.waitForSleepers(1))
        try await network(harness, online: true)
        // Refused once more, on a schedule that started over.
        #expect(try await waiting(subscribed).attempt == 1)
        try await runWait(harness, .seconds(1))
        _ = try await nextLive(harness, subscribed)
        #expect(harness.fake.dataLinkOpenCount == 4)
        harness.client.stop()
    }

    @Test func hidingEveryViewStopsTheWaitAndShowingConnects() async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: BelfryDataError.disconnected(Self.busy))
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        let second = subscribe(harness, Self.counter("b"))
        #expect(try await waiting(first).retrying)
        #expect(try await waiting(second).retrying)
        try #require(await harness.dataClock.waitForSleepers(1))
        first.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 1)
        second.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        first.handle.resume()
        _ = try await nextLive(harness, first)
        #expect(harness.fake.dataLinkOpenCount == 2)
        harness.client.stop()
    }

    private func expectPolicyEnd(_ reason: String, live: Bool) async throws {
        let harness = try RelayHarness()
        if !live { harness.fake.failNextLink(with: BelfryDataError.disconnected(.policy(reason: reason))) }
        try await harness.connect()
        let subscribed: Subscribed
        if live {
            let (view, link, _) = try await openLive(harness)
            subscribed = view
            link.end(.policy(reason: reason))
        } else {
            subscribed = subscribe(harness)
        }
        let event = await subscribed.events.next()
        #expect(event == .ended(.disconnected(.policy(reason: reason))))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test(arguments: [BelfryCloseReason.deviceUnpaired, "not permitted: this device is not paired"], [false, true])
    func anUnpairedMacsViewsStillEnd(reason: String, live: Bool) async throws {
        try await expectPolicyEnd(reason, live: live)
    }

    @Test(arguments: [BelfryCloseReason.ownerChanged, BelfryCloseReason.ownerRemoved], [false, true])
    func aChangedOwnerStillEndsTheViews(reason: String, live: Bool) async throws {
        try await expectPolicyEnd(reason, live: live)
    }

    // MARK: - Waiting for the server's operation budget (#1226)

    private static let overBudget = DataError(code: .limit, message: "too many requests; try again in 1 s", reason: DataErrorReason.operationBudget)

    /// The next interruption, which has to say that the view waits its turn.
    private func waitingForTurn(_ subscribed: Subscribed) async throws -> GatewayDataInterrupted {
        let interruption = try await waiting(subscribed)
        guard case .dataRequestFailed(let refusal) = interruption.error else {
            Issue.record("expected a refusal, got \(interruption.error)")
            return interruption
        }
        #expect(refusal.code == .limit)
        #expect(refusal.reason == DataErrorReason.operationBudget)
        #expect(interruption.retrying)
        return interruption
    }

    /// The connection's next open, and that `subscribed` heard of it.
    @discardableResult
    private func opensNext(_ link: FakeBelfryDataLink, _ subscribed: Subscribed, _ source: String) async throws -> FakeBelfryDataSubscription {
        let belfry = try #require(await link.opens.next())
        #expect(belfry.open == Self.counter(source))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: link.epoch))
        return belfry
    }

    @Test func aViewRefusedForTheBudgetSaysItIsWaiting() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, _) = try await openLive(harness, Self.counter("live"))
        link.refuse(next: Self.overBudget)
        let view = subscribe(harness, Self.counter("a"))
        #expect(try await waitingForTurn(view).attempt == 1)
        // One that joins it hears so at once.
        let joiner = subscribe(harness, Self.counter("a"))
        #expect(try await waitingForTurn(joiner).attempt == 1)
        #expect(link.openAttemptCount == 2)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, view, "a")
        #expect(await joiner.events.next() == .opened(Self.opened, epoch: "e1"))
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func waitingViewsOpenOneAfterTheOther() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, _) = try await openLive(harness, Self.counter("a"))
        var views = ["a": first]
        for source in ["b", "c"] {
            let view = subscribe(harness, Self.counter(source))
            try await opensNext(link, view, source)
            views[source] = view
        }
        let next = FakeBelfryDataLink(epoch: "e2")
        for _ in views { next.refuse(next: Self.overBudget) }
        harness.fake.queueLink(next)
        link.end(.failed(code: nil, reason: "lost"))
        for view in views.values { #expect(try await waiting(view).attempt == 1) }
        try await runWait(harness, .seconds(1))
        for view in views.values { #expect(try await waitingForTurn(view).attempt == 1) }
        #expect(next.openAttemptCount == 3)
        for opened in 1...3 {
            try await runWait(harness, .seconds(1))
            let belfry = try #require(await next.opens.next())
            let source = try #require(views.keys.first { Self.counter($0) == belfry.open })
            let view = try #require(views[source])
            views[source] = nil
            #expect(await view.events.next() == .opened(Self.opened, epoch: "e2"))
            #expect(next.openAttemptCount == 3 + opened)
            #expect(views.values.allSatisfy { $0.events.buffered.isEmpty })
        }
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func aSecondBudgetRefusalWaitsLonger() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        for _ in 0..<7 { link.refuse(next: Self.overBudget) }
        harness.fake.queueLink(link)
        try await harness.connect()
        let view = subscribe(harness, Self.counter("a"))
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)]
        for (index, delay) in delays.enumerated() {
            #expect(try await waitingForTurn(view).attempt == index + 1)
            #expect(link.openAttemptCount == index + 1)
            try await runWait(harness, delay)
        }
        try await opensNext(link, view, "a")
        harness.client.stop()
    }

    @Test func aNewViewWaitsBehindTheOthers() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: Self.overBudget)
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(first)
        let second = subscribe(harness, Self.counter("b"))
        _ = try await waitingForTurn(second)
        #expect(link.openAttemptCount == 1)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, first, "a")
        #expect(link.openAttemptCount == 2)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, second, "b")
        harness.client.stop()
    }

    @Test func closingAWaitingViewOpensNothing() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, _) = try await openLive(harness, Self.counter("live"))
        link.refuse(next: Self.overBudget)
        let view = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(view)
        try #require(await harness.dataClock.waitForSleepers(1))
        view.handle.close()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(await harness.dataClock.advance(by: .seconds(60)) == 0)
        #expect(link.openAttemptCount == 2)
        harness.client.stop()
    }

    @Test func closingTheViewBeingOpenedLetsTheNextOneOpen() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: Self.overBudget)
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(first)
        let second = subscribe(harness, Self.counter("b"))
        _ = try await waitingForTurn(second)
        let gate = TestTeardownReapGate()
        defer { gate.open() }
        link.holdNextOpen(at: gate)
        try await runWait(harness, .seconds(1))
        try #require(await gate.waitForParkedWaiter())
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        first.handle.close()
        await settle(harness)
        gate.open()
        // The answer comes too late: that subscription is closed again.
        let late = try #require(await link.opens.next())
        #expect(late.open == Self.counter("a"))
        #expect(await late.closes.next() == 1)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, second, "b")
        #expect(first.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func hidingAWaitingViewTakesItOutOfTheQueue() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: Self.overBudget)
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(first)
        let second = subscribe(harness, Self.counter("b"))
        _ = try await waitingForTurn(second)
        // Shown again, it is behind the other one.
        first.handle.pause()
        first.handle.resume()
        _ = try await waitingForTurn(first)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, second, "b")
        // Hidden while nothing else waits: no timer is left.
        try #require(await harness.dataClock.waitForSleepers(1))
        first.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(await harness.dataClock.advance(by: .seconds(60)) == 0)
        #expect(link.openAttemptCount == 2)
        first.handle.resume()
        try await opensNext(link, first, "a")
        harness.client.stop()
    }

    @Test func aDropWhileViewsWaitStartsOver() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: Self.overBudget)
        harness.fake.queueLink(link)
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e2"))
        try await harness.connect()
        var views: [Subscribed] = []
        for source in ["a", "b"] {
            let view = subscribe(harness, Self.counter(source))
            _ = try await waitingForTurn(view)
            views.append(view)
        }
        try #require(await harness.dataClock.waitForSleepers(1))
        link.end(.failed(code: nil, reason: "lost"))
        for view in views {
            let interruption = try await waiting(view)
            #expect(interruption.error == .transport(domain: BelfryPolicyClose.dataConnectionDomain, code: 0, message: "lost"))
            #expect(interruption.attempt == 1)
        }
        // Only the reconnect waits, and it opens both at once.
        try await runWait(harness, .seconds(1))
        let next = try #require(await harness.fake.dataLinks.next(where: { $0 !== link }))
        for _ in views { _ = try #require(await next.opens.next()) }
        for view in views { #expect(await view.events.next() == .opened(Self.opened, epoch: "e2")) }
        #expect(link.openAttemptCount == 1)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func wakeOpensTheFirstWaitingViewAtOnce() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        for _ in 0..<3 { link.refuse(next: Self.overBudget) }
        harness.fake.queueLink(link)
        try await harness.connect()
        let view = subscribe(harness, Self.counter("a"))
        #expect(try await waitingForTurn(view).attempt == 1)
        try await runWait(harness, .seconds(1))
        #expect(try await waitingForTurn(view).attempt == 2)
        try #require(await harness.dataClock.waitForSleepers(1))
        try await network(harness, online: true)
        // Asked at once and refused again; the waits start over.
        #expect(try await waitingForTurn(view).attempt == 1)
        #expect(link.openAttemptCount == 3)
        try await runWait(harness, .seconds(1))
        try await opensNext(link, view, "a")
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func twoServersWaitSeparately() async throws {
        let harness = try RelayHarness()
        let otherPin = KeyPin(hex: "bb22")
        try harness.folder.store().save(PairedDevice(pin: otherPin, name: "studio", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: RelayHarness.address)
        let links = [FakeBelfryDataLink(), FakeBelfryDataLink()]
        links[0].refuse(next: Self.overBudget)
        links[0].refuse(next: Self.overBudget)
        links[1].refuse(next: Self.overBudget)
        links.forEach { harness.fake.queueLink($0) }
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        #expect(try await waitingForTurn(first).attempt == 1)
        try await runWait(harness, .seconds(1))
        #expect(try await waitingForTurn(first).attempt == 2)
        try #require(await harness.dataClock.waitForSleepers(1))
        // The other server's wait starts at 1 s and runs beside this one's 2 s.
        let second = subscribe(harness, Self.counter("b"), target: GatewayServerTarget(pin: otherPin.hex))
        #expect(try await waitingForTurn(second).attempt == 1)
        try #require(await harness.dataClock.waitForSleepers(2))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        try await opensNext(links[1], second, "b")
        #expect(links[0].openAttemptCount == 2)
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        try await opensNext(links[0], first, "a")
        harness.client.stop()
    }

    @Test func aViewHiddenWhileBeingOpenedAndThenRefusedLetsTheNextOneOpen() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: Self.overBudget)
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(first)
        let second = subscribe(harness, Self.counter("b"))
        _ = try await waitingForTurn(second)
        let gate = TestTeardownReapGate()
        defer { gate.open() }
        link.holdNextOpen(at: gate)
        link.refuse(next: Self.overBudget)
        try await runWait(harness, .seconds(1))
        try #require(await gate.waitForParkedWaiter())
        first.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        gate.open()
        try await runWait(harness, .seconds(1))
        try await opensNext(link, second, "b")
        #expect(first.events.buffered.isEmpty)
        first.handle.resume()
        try await opensNext(link, first, "a")
        harness.client.stop()
    }

    @Test func aWaitingViewLeavesTheQueueOnceItsLastVisiblePaneCloses() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, _) = try await openLive(harness, Self.counter("live"))
        link.refuse(next: Self.overBudget)
        let visible = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(visible)
        let hidden = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(hidden)
        try #require(await harness.dataClock.waitForSleepers(1))
        hidden.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 1)
        visible.handle.close()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(link.openAttemptCount == 2)
        hidden.handle.resume()
        try await opensNext(link, hidden, "a")
        harness.client.stop()
    }

    @Test func theAppGoingAwayEndsTheQueue() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, belfry) = try await openLive(harness, Self.counter("live"))
        link.refuse(next: Self.overBudget)
        for source in ["a", "b"] { _ = try await waitingForTurn(subscribe(harness, Self.counter(source))) }
        try #require(await harness.dataClock.waitForSleepers(1))
        harness.client.stop()
        #expect(await belfry.closes.next() == 1)
        // The hub lets go of every subscription in the turn that closed this one.
        await withCheckedContinuation { continuation in harness.service.queue.async { continuation.resume() } }
        // The last app took the connection with it, without a linger.
        #expect(await link.closed.next() == true)
        #expect(link.openAttemptCount == 2)
        #expect(harness.dataClock.pendingCount == 0)
    }

    @Test func aWaitingViewRefusedForAnotherReasonLetsTheNextOneOpen() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        let final = DataError(code: .limit, message: "m", reason: DataErrorReason.perHost)
        for refusal in [Self.overBudget, Self.overBudget, final] { link.refuse(next: refusal) }
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.counter("a"))
        _ = try await waitingForTurn(first)
        let second = subscribe(harness, Self.counter("b"))
        _ = try await waitingForTurn(second)
        try await runWait(harness, .seconds(1))
        #expect(try await waitingForTurn(first).attempt == 2)
        try await runWait(harness, .seconds(2))
        #expect(await first.events.next() == .ended(.refused(final)))
        // The first one's refusals don't make this one wait longer.
        try await runWait(harness, .seconds(1))
        try await opensNext(link, second, "b")
        harness.client.stop()
    }

    // MARK: - Waiting for a place the server still counts as taken (#1226)

    private static let deviceFull = DataError(code: .limit, message: "at most 2 counter/1 subscriptions per device; close one first",
                                              reason: DataErrorReason.perDevice)

    private func waitingForPlace(_ subscribed: Subscribed) async throws -> GatewayDataInterrupted {
        let interruption = try await waiting(subscribed)
        #expect(interruption.error == .dataRequestFailed(Self.deviceFull))
        #expect(interruption.retrying)
        return interruption
    }

    /// `counter` "a" was live, the connection dropped, and `next`, which has to have a refusal ready, refused it once.
    private func refusedAfterADrop(_ harness: RelayHarness, next: FakeBelfryDataLink) async throws -> Subscribed {
        try await harness.connect()
        let (view, link, _) = try await openLive(harness, Self.counter("a"))
        harness.fake.queueLink(next)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try await waiting(view).attempt == 1)
        try await runWait(harness, .seconds(1))
        #expect(try #require(await harness.fake.dataLinks.next()) === next)
        #expect(try await waitingForPlace(view).attempt == 1)
        return view
    }

    /// As two Logs Panes with different predicates after one unclean drop.
    @Test func viewsLiveBeforeADropWaitForTheirPlaces() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, _) = try await openLive(harness, Self.counter("a"))
        let second = subscribe(harness, Self.counter("b"))
        try await opensNext(link, second, "b")
        let next = FakeBelfryDataLink(epoch: "e2")
        for _ in 0..<2 { next.refuse(next: Self.deviceFull) }
        harness.fake.queueLink(next)
        link.end(.failed(code: nil, reason: "lost"))
        for view in [first, second] { #expect(try await waiting(view).attempt == 1) }
        try await runWait(harness, .seconds(1))
        for view in [first, second] { #expect(try await waitingForPlace(view).attempt == 1) }
        #expect(next.openAttemptCount == 2)
        // Each waits on its own.
        try #require(await harness.dataClock.waitForSleepers(2))
        #expect(await harness.dataClock.advance(by: .milliseconds(999)) == 0)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 2)
        for _ in 0..<2 { _ = try #require(await next.opens.next()) }
        for view in [first, second] { #expect(await view.events.next() == .opened(Self.opened, epoch: "e2")) }
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func aViewWithoutAPlaceEndsAfterAMinuteAndHoldsUpNoOther() async throws {
        let harness = try RelayHarness()
        let next = FakeBelfryDataLink(epoch: "e2")
        next.refuse(next: Self.deviceFull)
        let view = try await refusedAfterADrop(harness, next: next)
        let other = subscribe(harness, Self.counter("b"))
        try await opensNext(next, other, "b")
        for _ in 0..<6 { next.refuse(next: Self.deviceFull) }
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
        for (index, delay) in delays.enumerated() {
            if index > 0 { #expect(try await waitingForPlace(view).attempt == index + 1) }
            try await runWait(harness, delay)
        }
        #expect(await view.events.next() == .ended(.refused(Self.deviceFull)))
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(next.openAttemptCount == 8)
        harness.client.stop()
    }

    /// Nothing of this view can be on a dead connection.
    @Test func aViewRefusedAPlaceOnItsFirstOpenEndsAtOnce() async throws {
        let harness = try RelayHarness()
        let next = FakeBelfryDataLink(epoch: "e2")
        next.refuse(next: Self.deviceFull)
        _ = try await refusedAfterADrop(harness, next: next)
        next.refuse(next: Self.deviceFull)
        let new = subscribe(harness, Self.counter("b"))
        #expect(await new.events.next() == .ended(.refused(Self.deviceFull)))
        #expect(next.openAttemptCount == 2)
        harness.client.stop()
    }

    @Test func hidingAViewStopsItsWaitForAPlaceAndShowingAsksAgain() async throws {
        let harness = try RelayHarness()
        let next = FakeBelfryDataLink(epoch: "e2")
        next.refuse(next: Self.deviceFull)
        let view = try await refusedAfterADrop(harness, next: next)
        try #require(await harness.dataClock.waitForSleepers(1))
        view.handle.pause()
        await settle(harness)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(next.openAttemptCount == 1)
        view.handle.resume()
        try await opensNext(next, view, "a")
        harness.client.stop()
    }

    @Test func anotherDropAndWakeStartTheWaitForAPlaceOver() async throws {
        let harness = try RelayHarness()
        let next = FakeBelfryDataLink(epoch: "e2")
        for _ in 0..<3 { next.refuse(next: Self.deviceFull) }
        let view = try await refusedAfterADrop(harness, next: next)
        try await runWait(harness, .seconds(1))
        #expect(try await waitingForPlace(view).attempt == 2)
        try #require(await harness.dataClock.waitForSleepers(1))
        try await network(harness, online: true)
        #expect(try await waitingForPlace(view).attempt == 1)
        try #require(await harness.dataClock.waitForSleepers(1))
        let last = FakeBelfryDataLink(epoch: "e3")
        last.refuse(next: Self.deviceFull)
        harness.fake.queueLink(last)
        next.end(.failed(code: nil, reason: "lost"))
        // Only the reconnect waits now. It is the second in a row.
        #expect(try await waiting(view).attempt == 2)
        try await runWait(harness, .seconds(2))
        #expect(try await waitingForPlace(view).attempt == 1)
        try await runWait(harness, .seconds(1))
        try await opensNext(last, view, "a")
        #expect(next.openAttemptCount == 3)
        harness.client.stop()
    }

    @Test(arguments: [DataErrorReason.perDevice, DataErrorReason.perHost, "something new", nil])
    func aViewRefusedForAnotherLimitEndsAndPromisesNothing(reason: String?) async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (_, link, _) = try await openLive(harness, Self.counter("live"))
        let refusal = DataError(code: .limit, message: "m", reason: reason)
        link.refuse(next: refusal)
        let view = subscribe(harness, Self.counter("a"))
        #expect(await view.events.next() == .ended(.refused(refusal)))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(link.openAttemptCount == 2)
        #expect(!RemoteTerminalError(dataEnded: .refused(refusal), serverName: "mini").message.contains("will try"))
        harness.client.stop()
    }

    private static let permissionsChanged = BelfryDataConnectionEnd.permissionsChanged(reason: BelfryCloseReason.permissionsChanged)

    private func hasInterruption(_ subscribed: Subscribed) -> Bool {
        subscribed.events.buffered.contains { if case .interrupted = $0 { true } else { false } }
    }

    @Test func permissionsChangeReconnectsAtOnceWithoutBackoff() async throws {
        let harness = try RelayHarness()
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e1"))
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e2"))
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(Self.permissionsChanged)
        let (next, _) = try await nextLive(harness, subscribed)
        #expect(next.epoch == "e2")
        #expect(harness.dataClock.pendingCount == 0)
        #expect(!hasInterruption(subscribed))
        harness.client.stop()
    }

    @Test func permissionsChangeKeepsPermittedAndParksLostSubscriptions() async throws {
        let harness = try RelayHarness()
        let refusal = DataError(code: .notPermitted, message: "this device may not use logs/1")
        let second = FakeBelfryDataLink(epoch: "e2")
        second.refuse(service: "logs", with: refusal)
        harness.fake.queueLink(FakeBelfryDataLink(epoch: "e1"))
        harness.fake.queueLink(second)
        try await harness.connect()
        let (counter, link, _) = try await openLive(harness)
        let logs = subscribe(harness, DataOpen(service: "logs", version: 1, topic: "stream"))
        _ = try #require(await link.opens.next())
        #expect(await logs.events.next() == .opened(DataOpened(service: "logs", version: 1), epoch: "e1"))
        link.end(Self.permissionsChanged)
        #expect(try #require(await harness.fake.dataLinks.next(where: { $0 === second })) === second)
        let belfry = try #require(await second.opens.next())
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e2"))
        await deliver(belfry, to: counter)
        #expect(await logs.events.next() == parked(logs, refusal))
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func secondPermissionsChangeBeforeHealthyBacksOff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(Self.permissionsChanged)
        let (next, _) = try await nextLive(harness, subscribed)
        next.end(Self.permissionsChanged)
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(interruption.attempt == 1)
        #expect(interruption.retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .milliseconds(999)) == 0)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
        _ = try await nextLive(harness, subscribed)
        #expect(harness.fake.dataLinkOpenCount == 3)
        harness.client.stop()
    }

    @Test func permissionsChangeAfterAHealthyConnectionReconnectsAtOnceAgain() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(Self.permissionsChanged)
        let (next, belfry) = try await nextLive(harness, subscribed)
        await deliver(belfry, to: subscribed)
        #expect(await harness.dataClock.advance(by: GatewayDataBackoff.healthyAfter) == 0)
        next.end(Self.permissionsChanged)
        _ = try await nextLive(harness, subscribed)
        #expect(harness.fake.dataLinkOpenCount == 3)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(!hasInterruption(subscribed))
        harness.client.stop()
    }

    @Test func policyEndAfterAPermissionsReconnectStops() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(Self.permissionsChanged)
        let (next, _) = try await nextLive(harness, subscribed)
        next.end(.policy(reason: BelfryCloseReason.deviceUnpaired))
        #expect(await ended(subscribed.events) == .disconnected(.policy(reason: BelfryCloseReason.deviceUnpaired)))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 2)
        harness.client.stop()
    }

    @Test func permissionsChangeWhileEveryoneIsPausedWaitsForAResume() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        link.end(Self.permissionsChanged)
        subscribed.handle.resume()
        #expect(await harness.fake.dataLinkOpens.next(where: { $0 >= 2 }) == 2)
        let next = try #require(await harness.fake.dataLinks.next(where: { $0 !== link }))
        _ = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(!hasInterruption(subscribed))
        harness.client.stop()
    }

    @Test func permissionsChangeDuringConnectReconnectsAtOnce() async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: BelfryDataError.disconnected(.permissionsChanged(reason: "x")))
        try await harness.connect()
        let subscribed = subscribe(harness)
        _ = try await nextLive(harness, subscribed)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(!hasInterruption(subscribed))
        harness.client.stop()
    }

    @Test func notFoundHTTPEndsAsUnsupported() async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: BelfryDataError.disconnected(.http(status: 404)))
        try await harness.connect()
        let subscribed = subscribe(harness)
        #expect(await ended(subscribed.events) == .disconnected(.http(status: 404)))
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func unauthorizedEndsAsSignInRequired() async throws {
        let harness = try RelayHarness()
        let challenge = BelfryAuthChallenge(error: .invalidToken, description: "sign in", maxAge: 60)
        harness.fake.failNextLink(with: BelfryClientError.unauthorized(challenge))
        try await harness.connect()
        let subscribed = subscribe(harness)
        #expect(await ended(subscribed.events) == .disconnected(.unauthorized(GatewayAuthChallenge(challenge))))
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func noReconnectWhileEverySubscriberIsPaused() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        link.end(.failed(code: 1006, reason: "lost"))
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(!interruption.retrying)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func resumeWhileDisconnectedConnectsOnceAndKeepsTheBackoff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        link.end(.failed(code: 1006, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying == false)
        harness.fake.failNextLink(with: URLError(.cannotConnectToHost))
        subscribed.handle.resume()
        #expect(await harness.fake.dataLinkOpens.next(where: { $0 >= 2 }) == 2)
        let interruption = try #require(await interrupted(subscribed.events))
        #expect(interruption.attempt == 2)
        #expect(interruption.retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 0)
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        let next = try #require(await harness.fake.dataLinks.next(where: { $0 !== link }))
        _ = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        harness.client.stop()
    }

    @Test func appDisconnectClosesItsSubscriptions() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        harness.client.stop()
        #expect(await belfry.closes.next() == 1)
        guard case .failed(.gatewayUnavailable)? = await ended(subscribed.events) else {
            Issue.record("expected gatewayUnavailable")
            return
        }
    }

    @Test func unpairingEndsSubscriptionsAsNotPaired() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        _ = try await harness.call(.remove(pin: RelayHarness.target.pin)).get()
        #expect(await ended(subscribed.events) == .failed(.notPaired(pin: RelayHarness.target.pin)))
        #expect(await link.closed.next() == true)
        harness.client.stop()
    }

    @Test func notPairedTargetEndsAtOnce() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let subscribed = subscribe(harness, target: GatewayServerTarget(pin: "ff00"))
        guard case .failed(.notPaired)? = await ended(subscribed.events) else {
            Issue.record("expected notPaired")
            return
        }
        #expect(harness.fake.dataLinkOpenCount == 0)
        harness.client.stop()
    }

    @Test func dataRequestAnswersThroughTheSubscription() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        let request = DataRequest(name: "echo", params: .object(["text": .string("hi")]))
        #expect(try await subscribed.handle.request(request) == .object(["text": .string("hi")]))
        #expect(await belfry.requests.next() == request)
        harness.client.stop()
    }

    @Test func dataRequestFailureCarriesTheServersCode() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        belfry.answer { _ in throw BelfryDataError.requestFailed(DataError(code: .notFound, message: "no such file")) }
        do {
            _ = try await subscribed.handle.request(DataRequest(name: "diff"))
            Issue.record("expected a failure")
        } catch {
            #expect(error == .dataRequestFailed(DataError(code: .notFound, message: "no such file")))
        }
        harness.client.stop()
    }

    @Test func dataRequestOnAClosedChannelIsCancelled() async throws {
        try await expectRequest(failingWith: BelfryDataError.closed, toBe: .other("cancelled"))
    }

    @Test func dataRequestOnAnEndedChannelIsCancelled() async throws {
        try await expectRequest(failingWith: BelfryDataError.ended(DataEnded(reason: .targetEnded)), toBe: .other("cancelled"))
    }

    @Test func dataRequestOnADroppedConnectionIsNotLive() async throws {
        try await expectRequest(failingWith: BelfryDataError.disconnected(.restarting(reason: "hand-off")), toBe: .dataSubscriptionNotLive)
    }

    private func expectRequest(failingWith thrown: BelfryDataError, toBe expected: GatewayCallError) async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness)
        belfry.answer { _ in throw thrown }
        do {
            _ = try await subscribed.handle.request(DataRequest(name: "diff"))
            Issue.record("expected a failure")
        } catch {
            #expect(error == expected)
        }
        harness.client.stop()
    }

    @Test func dataRequestOnAnUnknownSubscriptionIsNotLive() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let result = await harness.call(.dataRequest(subscriptionID: 999, DataRequest(name: "echo")))
        #expect(result == .failure(.dataSubscriptionNotLive))
        harness.client.stop()
    }

    /// The app side here is a raw peer that doesn't read until every snapshot is queued.
    @Test func newestWinsUnderASlowApp() async throws {
        let pulled = AsyncMailbox<UInt64>()
        let harness = try RelayHarness(dataBudget: 16 * 1024, onDataPulled: { pulled.put($0) })
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        harness.service.addClient(fd: serviceFD)
        func write(_ message: GatewayMessage) {
            let data = message.encoded()
            _ = data.withUnsafeBytes { Darwin.write(peerFD, $0.baseAddress, $0.count) }
        }
        write(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        write(.dataOpen(GatewayDataOpen(subscriptionID: 5, target: RelayHarness.target, open: Self.counter("a"))))
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        // Far past the budget plus any socket buffer, so the writer backs up whatever the buffer size.
        let body = Data(repeating: 0x41, count: 256 * 1024)
        for seq in 1...50 { belfry.snapshot(seq: UInt64(seq), data: body) }
        for _ in 0..<50 { #expect(await pulled.next() == 5) }
        let peer = RawGatewayPeer(fd: peerFD)
        var seqs: [UInt64] = []
        while let message = await peer.messages.next() {
            guard case .dataPayload(let payload) = message else { continue }
            seqs.append(payload.seq)
            if payload.seq == 50 { break }
        }
        #expect(seqs.count <= 3)
        #expect(seqs.last == 50)
        belfry.finish()
        peer.close()
    }

    /// Two Panes on one server becoming visible together: the second resume
    /// lands while Belfry's resume is still on its way.
    @Test func secondResumeDuringABelfryResumeGetsOnlyTheFreshSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        let second = subscribe(harness)
        #expect(await second.events.next() == .opened(Self.opened, epoch: "e1"))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await first.events.next() == snapshot(first, seq: 1, "{\"n\":1}"))
        #expect(await second.events.next() == snapshot(second, seq: 1, "{\"n\":1}"))
        first.handle.pause()
        second.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        // Sent by the server before it took the pause: never kept.
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await belfry.pulls.next(where: { $0 >= 3 }) != nil)
        first.handle.resume()
        #expect(await belfry.resumes.next() == 1)
        second.handle.resume()
        // Messages are handled in order: once this open reaches the server, the second resume was handled.
        let other = subscribe(harness, Self.counter("b"))
        _ = try #require(await link.opens.next())
        #expect(await other.events.next() == .opened(Self.opened, epoch: "e1"))
        belfry.snapshot(seq: 3, "{\"n\":3}")
        #expect(await first.events.next() == snapshot(first, seq: 3, "{\"n\":3}"))
        #expect(await second.events.next() == snapshot(second, seq: 3, "{\"n\":3}"))
        #expect(belfry.resumeCount == 1)
        harness.client.stop()
    }

    @Test func joinDuringABelfryResumeGetsOnlyTheFreshSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await first.events.next() == snapshot(first, seq: 1, "{\"n\":1}"))
        first.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        first.handle.resume()
        #expect(await belfry.resumes.next() == 1)
        let joiner = subscribe(harness)
        #expect(await joiner.events.next() == .opened(Self.opened, epoch: "e1"))
        let other = subscribe(harness, Self.counter("b"))
        _ = try #require(await link.opens.next())
        #expect(await other.events.next() == .opened(Self.opened, epoch: "e1"))
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await joiner.events.next() == snapshot(joiner, seq: 2, "{\"n\":2}"))
        #expect(await first.events.next() == snapshot(first, seq: 2, "{\"n\":2}"))
        #expect(link.openedCount == 2)
        harness.client.stop()
    }

    @Test func pausingDuringTheBackoffCancelsTheRetry() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        subscribed.handle.pause()
        // Messages are handled in order and a data request answers from the hub's queue: once it answers, the pause was handled.
        #expect(await harness.call(.dataRequest(subscriptionID: 999, DataRequest(name: "echo"))) == .failure(.dataSubscriptionNotLive))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(await harness.dataClock.advance(by: .seconds(30)) == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        subscribed.handle.resume()
        #expect(await harness.fake.dataLinkOpens.next(where: { $0 >= 2 }) == 2)
        let next = try #require(await harness.fake.dataLinks.next(where: { $0 !== link }))
        let belfry = try #require(await next.opens.next())
        #expect(belfry.open == Self.counter("a"))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        harness.client.stop()
    }

    @Test func pausedOpenOnALiveLinkSendsNothingToTheServer() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (first, link, belfry) = try await openLive(harness)
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await first.events.next() == snapshot(first, seq: 1, "{\"n\":1}"))
        first.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        // A paused joiner of a Belfry-paused share gets `opened` only.
        let joiner = subscribe(harness, paused: true)
        #expect(await joiner.events.next() == .opened(Self.opened, epoch: "e1"))
        // A paused open of a new share opens nothing on the server.
        let fresh = subscribe(harness, Self.counter("c"), paused: true)
        // Belfry calls on a connection go out in order: once this open arrives, a resume or an open of "c" would have too.
        let other = subscribe(harness, Self.counter("b"))
        let otherBelfry = try #require(await link.opens.next())
        #expect(otherBelfry.open == Self.counter("b"))
        #expect(await other.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(belfry.resumeCount == 0)
        #expect(link.openedCount == 2)
        #expect(joiner.events.buffered.isEmpty)
        #expect(fresh.events.buffered.isEmpty)
        fresh.handle.resume()
        let freshBelfry = try #require(await link.opens.next())
        #expect(freshBelfry.open == Self.counter("c"))
        #expect(await fresh.events.next() == .opened(Self.opened, epoch: "e1"))
        joiner.handle.resume()
        #expect(await belfry.resumes.next() == 1)
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await joiner.events.next() == snapshot(joiner, seq: 2, "{\"n\":2}"))
        harness.client.stop()
    }

    /// The app side is a raw peer that reads only after the connection is back.
    @Test func droppedConnectionDropsPayloadsWaitingFromIt() async throws {
        let pulled = AsyncMailbox<UInt64>()
        let harness = try RelayHarness(dataBudget: 16 * 1024, onDataPulled: { pulled.put($0) })
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        harness.service.addClient(fd: serviceFD)
        func write(_ message: GatewayMessage) {
            let data = message.encoded()
            _ = data.withUnsafeBytes { Darwin.write(peerFD, $0.baseAddress, $0.count) }
        }
        write(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        write(.dataOpen(GatewayDataOpen(subscriptionID: 5, target: RelayHarness.target, open: Self.counter("a"))))
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        // The first fills the writer; the second waits in the outbox.
        let body = Data(repeating: 0x41, count: 256 * 1024)
        for seq in 1...2 { belfry.snapshot(seq: UInt64(seq), data: body) }
        for _ in 0..<2 { #expect(await pulled.next() == 5) }
        link.end(.failed(code: nil, reason: "lost"))
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        let next = try #require(await harness.fake.dataLinks.next(where: { $0 !== link }))
        let fresh = try #require(await next.opens.next())
        let peer = RawGatewayPeer(fd: peerFD)
        var opens = 0
        var after: [UInt64] = []
        while let message = await peer.messages.next() {
            switch message {
            case .dataOpened:
                opens += 1
                // By the time the second `opened` is read, a payload left waiting would be in the writer behind it.
                if opens == 2 { fresh.snapshot(seq: 100, "{\"n\":100}") }
            case .dataPayload(let payload) where opens == 2:
                after.append(payload.seq)
            default:
                break
            }
            if after.last == 100 { break }
        }
        #expect(after == [100])
        fresh.finish()
        peer.close()
    }

    @Test func terminalStreamKeepsFlowingWhileASubscriptionIsBackedUp() async throws {
        let paused = AsyncMailbox<UInt64>()
        let pulled = AsyncMailbox<UInt64>()
        let harness = try RelayHarness(writerHighWater: 256 * 1024, writerLowWater: 64 * 1024, onStreamPaused: { paused.put($0) },
                                       dataBudget: 16 * 1024, onDataPulled: { pulled.put($0) })
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        harness.service.addClient(fd: serviceFD)
        func write(_ message: GatewayMessage) {
            let data = message.encoded()
            _ = data.withUnsafeBytes { Darwin.write(peerFD, $0.baseAddress, $0.count) }
        }
        write(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        write(.dataOpen(GatewayDataOpen(subscriptionID: 5, target: RelayHarness.target, open: Self.counter("a"))))
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        let body = Data(repeating: 0x41, count: 32 * 1024)
        for seq in 1...20 { belfry.snapshot(seq: UInt64(seq), data: body) }
        for _ in 0..<20 { #expect(await pulled.next() == 5) }
        write(.streamOpen(GatewayStreamOpen(streamID: 7, target: RelayHarness.target, terminalID: "t1", role: .controller)))
        let opened = try #require(await harness.fake.openedStreams.next())
        for index in 0..<8 { opened.stream.yield(.output(Data(repeating: UInt8(index), count: 4 * 1024))) }
        // The pump asks for a ninth frame only once the eighth is in the writer.
        #expect(await opened.stream.pulls.next(where: { $0 >= 9 }) == 9)
        #expect(paused.buffered.isEmpty)
        let peer = RawGatewayPeer(fd: peerFD)
        var order: [String] = []
        var outputs: [UInt8] = []
        while let message = await peer.messages.next() {
            switch message {
            case .streamData(_, let data):
                if case .output(let bytes) = try StreamFrame(decoding: data) { outputs.append(bytes.first ?? 0xFF) }
                order.append("t")
            case .dataPayload(let payload):
                order.append("d\(payload.seq)")
            default:
                continue
            }
            if order.last == "d20" { break }
        }
        #expect(outputs == (0..<8).map { UInt8($0) })
        let lastTerminal = try #require(order.lastIndex(of: "t"))
        #expect(Array(order[(lastTerminal + 1)...]) == ["d20"])
        #expect(paused.buffered.isEmpty)
        opened.stream.close()
        belfry.finish()
        peer.close()
    }

    // MARK: - Parked (#0903)

    private static let logs = DataOpen(service: "logs", version: 1, topic: "stream")
    private static let logsOpened = DataOpened(service: "logs", version: 1)
    private static let logsRefusal = DataError(code: .notPermitted, message: "this device may not use logs/1")

    private func parked(_ subscribed: Subscribed, _ refusal: DataError = logsRefusal) -> GatewayDataEvent {
        .interrupted(GatewayDataInterrupted(subscriptionID: subscribed.id, error: .dataRequestFailed(refusal), attempt: 0, retrying: false))
    }

    private func withholdingLogs(epoch: String = "e1") -> FakeBelfryDataLink {
        let link = FakeBelfryDataLink(epoch: epoch)
        link.refuse(service: "logs", with: Self.logsRefusal)
        return link
    }

    private func hasEnded(_ subscribed: Subscribed) -> Bool {
        subscribed.events.buffered.contains { if case .ended = $0 { true } else { false } }
    }

    @Test func notPermittedRefusalParksAndTellsTheAppItIsWaiting() async throws {
        let harness = try RelayHarness()
        harness.fake.queueLink(withholdingLogs())
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        #expect(!hasEnded(logs))
        harness.client.stop()
    }

    @Test func parkedSubscriberKeepsTheLinkOpen() async throws {
        let harness = try RelayHarness()
        let link = withholdingLogs()
        harness.fake.queueLink(link)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(await harness.dataClock.advance(by: .seconds(31)) == 0)
        #expect(!link.isClosed)
        logs.handle.close()
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(30)) == 1)
        #expect(await link.closed.next() == true)
        harness.client.stop()
    }

    @Test func notPermittedSubscriberReopensOnceAfterAPermissionsReconnect() async throws {
        let harness = try RelayHarness()
        let first = withholdingLogs()
        let second = FakeBelfryDataLink(epoch: "e2")
        harness.fake.queueLink(first)
        harness.fake.queueLink(second)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        first.end(Self.permissionsChanged)
        #expect(try #require(await harness.fake.dataLinks.next(where: { $0 === second })) === second)
        let belfry = try #require(await second.opens.next())
        #expect(await logs.events.next() == .opened(Self.logsOpened, epoch: "e2"))
        await deliver(belfry, to: logs)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(second.openAttemptCount == 1)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func parkedSubscriberRefusedAgainStaysParkedWithoutRetry() async throws {
        let harness = try RelayHarness()
        let first = withholdingLogs()
        let second = withholdingLogs(epoch: "e2")
        harness.fake.queueLink(first)
        harness.fake.queueLink(second)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        first.end(Self.permissionsChanged)
        #expect(await logs.events.next() == parked(logs))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(second.openedCount == 0)
        #expect(second.openAttemptCount == 1)
        #expect(!second.isClosed)
        harness.client.stop()
    }

    @Test func parkedLinkUpPastHealthyReconnectsAtOnceOnTheNextPermissionsChange() async throws {
        let harness = try RelayHarness()
        let first = withholdingLogs()
        let second = withholdingLogs(epoch: "e2")
        let third = FakeBelfryDataLink(epoch: "e3")
        harness.fake.queueLink(first)
        harness.fake.queueLink(second)
        harness.fake.queueLink(third)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        first.end(Self.permissionsChanged)
        #expect(await logs.events.next() == parked(logs))
        #expect(await harness.dataClock.advance(by: GatewayDataBackoff.healthyAfter) == 0)
        second.end(Self.permissionsChanged)
        let belfry = try #require(await third.opens.next())
        #expect(await logs.events.next() == .opened(Self.logsOpened, epoch: "e3"))
        await deliver(belfry, to: logs)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 3)
        #expect(!logs.events.buffered.contains { if case .interrupted(let interruption) = $0 { interruption.retrying } else { false } })
        harness.client.stop()
    }

    @Test func secondPermissionsChangeOnAParkedLinkBeforeHealthyRecoversAfterTheBackoff() async throws {
        let harness = try RelayHarness()
        let first = withholdingLogs()
        let second = withholdingLogs(epoch: "e2")
        let third = FakeBelfryDataLink(epoch: "e3")
        harness.fake.queueLink(first)
        harness.fake.queueLink(second)
        harness.fake.queueLink(third)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        first.end(Self.permissionsChanged)
        #expect(await logs.events.next() == parked(logs))
        second.end(Self.permissionsChanged)
        let interruption = try #require(await interrupted(logs.events))
        #expect(interruption.attempt == 1)
        #expect(interruption.retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .milliseconds(999)) == 0)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(await harness.dataClock.advance(by: .milliseconds(1)) == 1)
        _ = try #require(await third.opens.next())
        #expect(await logs.events.next() == .opened(Self.logsOpened, epoch: "e3"))
        #expect(harness.fake.dataLinkOpenCount == 3)
        harness.client.stop()
    }

    @Test func newSubscriberToAParkedShareIsToldAtOnce() async throws {
        let harness = try RelayHarness()
        let link = withholdingLogs()
        harness.fake.queueLink(link)
        try await harness.connect()
        let first = subscribe(harness, Self.logs)
        #expect(await first.events.next() == parked(first))
        let second = subscribe(harness, Self.logs)
        #expect(await second.events.next() == parked(second))
        #expect(link.openAttemptCount == 1)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func resumeDoesNotReopenAParkedShare() async throws {
        let harness = try RelayHarness()
        let link = withholdingLogs()
        harness.fake.queueLink(link)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        logs.handle.pause()
        logs.handle.resume()
        // A later open on the same connection, so the hub has handled the pause and resume.
        let counter = subscribe(harness)
        _ = try #require(await link.opens.next())
        #expect(await counter.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(link.openAttemptCount == 2)
        #expect(!logs.events.buffered.contains { if case .interrupted = $0 { true } else { false } })
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func parkedSubscriberEndsWhenTheServerIsUnpaired() async throws {
        let harness = try RelayHarness()
        let link = withholdingLogs()
        harness.fake.queueLink(link)
        try await harness.connect()
        let logs = subscribe(harness, Self.logs)
        #expect(await logs.events.next() == parked(logs))
        link.end(.policy(reason: BelfryCloseReason.deviceUnpaired))
        #expect(await ended(logs.events) == .disconnected(.policy(reason: BelfryCloseReason.deviceUnpaired)))
        #expect(harness.dataClock.pendingCount == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    // MARK: - Network changes (#0846)

    private func network(_ harness: RelayHarness, online: Bool) async throws {
        #expect(try await harness.call(.networkChanged(online: online)).get() == .done)
    }

    @Test func networkOfflineCancelsTheWaitingRetryAndReportsNotRetrying() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        try await network(harness, online: false)
        let parked = try #require(await interrupted(subscribed.events))
        #expect(!parked.retrying)
        #expect(harness.dataClock.pendingCount == 0)
        #expect(await harness.dataClock.advance(by: .seconds(60)) == 0)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func failureWhileOfflineDoesNotStartABackoff() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        try await network(harness, online: false)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying == false)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }

    @Test func networkOnlineReconnectsAWaitingLinkAtOnceWithTheAttemptReset() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).attempt == 1)
        #expect(await harness.dataClock.waitForSleepers(1))
        try await network(harness, online: true)
        let (next, _) = try await nextLive(harness, subscribed)
        #expect(harness.dataClock.pendingCount == 0)
        next.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).attempt == 1)
        harness.client.stop()
    }

    @Test func networkOnlineReconnectsALinkParkedWhileOffline() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness)
        try await network(harness, online: false)
        link.end(.failed(code: nil, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying == false)
        try await network(harness, online: true)
        _ = try await nextLive(harness, subscribed)
        harness.client.stop()
    }

    @Test func networkOnlineLeavesLiveLinksAlone() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        _ = try await openLive(harness)
        try await network(harness, online: true)
        #expect(harness.fake.dataLinkOpenCount == 1)
        harness.client.stop()
    }

    @Test func networkOnlineWithEverySubscriberPausedWaitsForAResume() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, belfry) = try await openLive(harness)
        subscribed.handle.pause()
        #expect(await belfry.pauses.next() == 1)
        link.end(.failed(code: 1006, reason: "lost"))
        #expect(try #require(await interrupted(subscribed.events)).retrying == false)
        try await network(harness, online: true)
        #expect(harness.fake.dataLinkOpenCount == 1)
        #expect(harness.dataClock.pendingCount == 0)
        harness.client.stop()
    }
}

/// `GatewayClient`'s data side against a raw peer playing the gateway.
nonisolated struct GatewayClientDataTests {
    private func connected(_ client: GatewayClient, _ peer: RawGatewayPeer) async -> Bool {
        let statuses = AsyncMailbox<GatewayClient.Status>()
        client.observeStatus { statuses.put($0) }
        guard case .hello? = await peer.messages.next() else { return false }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: .failed(reason: "test"))))
        return await statuses.next { if case .connected = $0 { true } else { false } } != nil
    }

    @Test func gatewayClosingInterruptsOpenDataSubscriptions() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        client.start()
        #expect(await connected(client, peer))
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = client.openData(target: RelayHarness.target, open: CounterDataService.open(source: "a")) { events.put($0) }
        guard case .dataOpen(let open)? = await peer.messages.next() else {
            Issue.record("expected dataOpen")
            return
        }
        #expect(open.subscriptionID == handle.subscriptionID)
        peer.send(.dataOpened(GatewayDataOpened(subscriptionID: open.subscriptionID, opened: GatewayDataRelayTests.opened, epoch: "e1")))
        #expect(await events.next() == .opened(GatewayDataRelayTests.opened, epoch: "e1"))
        peer.close()
        guard case .interrupted(let interrupted)? = await events.next(), case .gatewayUnavailable = interrupted.error else {
            Issue.record("expected interrupted")
            return
        }
        #expect(interrupted.retrying)
        client.stop()
    }

    @Test func openWhileConnectingWaitsForHello() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let events = AsyncMailbox<GatewayDataEvent>()
        // Not started: the open starts the connection and waits for the hello exchange.
        let handle = client.openData(target: RelayHarness.target, open: CounterDataService.open(source: "a"), paused: true) { events.put($0) }
        #expect(await connected(client, peer))
        #expect(await peer.messages.next() == .dataOpen(GatewayDataOpen(subscriptionID: handle.subscriptionID, target: RelayHarness.target,
                                                                         open: CounterDataService.open(source: "a"), paused: true)))
        // Paused in the open itself: no separate pause follows.
        handle.close()
        #expect(await peer.messages.next() == .dataClose(GatewayDataControl(subscriptionID: handle.subscriptionID)))
        handle.pause()
        handle.close()
        // After close, pause and close send nothing: the next message is a new open.
        let next = client.openData(target: RelayHarness.target, open: CounterDataService.open(source: "b")) { _ in }
        #expect(await peer.messages.next() == .dataOpen(GatewayDataOpen(subscriptionID: next.subscriptionID, target: RelayHarness.target,
                                                                         open: CounterDataService.open(source: "b"))))
        #expect(events.buffered.isEmpty)
        client.stop()
    }
}
