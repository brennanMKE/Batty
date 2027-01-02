// RemoteDataSubscriptionsTests.swift

@testable import BattyGatewayTestSupport
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyGatewayCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `GatewayRemoteData` over a real `GatewayService` and `GatewayClient`, with
/// scripted Belfry data connections behind the gateway.
@MainActor
struct RemoteDataSubscriptionsTests {
    static let server = RemoteServerRef(pin: RelayHarness.serverPin.hex, name: "mini")
    static let opened = DataOpened(service: "counter", version: 1)

    private struct Subscribed {
        var subscription: any RemoteDataSubscription
        var events: AsyncMailbox<RemoteDataEvent>
        /// One entry per delivery: whether it ran on the main thread.
        var onMain: AsyncMailbox<Bool>
    }

    private func subscribe(_ data: GatewayRemoteData, _ open: DataOpen = CounterDataService.open(source: "a"),
                           paused: Bool = false) throws -> Subscribed {
        let events = AsyncMailbox<RemoteDataEvent>()
        let onMain = AsyncMailbox<Bool>()
        let subscription = try #require(data.subscribe(server: Self.server, open: open, paused: paused) { event in
            onMain.put(Thread.isMainThread)
            events.put(event)
        })
        return Subscribed(subscription: subscription, events: events, onMain: onMain)
    }

    private func remoteData(_ harness: RelayHarness) -> GatewayRemoteData {
        GatewayRemoteData(client: harness.client, isEnabled: { true })
    }

    /// Subscribes and returns once `opened` arrives.
    private func openLive(_ harness: RelayHarness, _ data: GatewayRemoteData,
                          _ open: DataOpen = CounterDataService.open(source: "a")) async throws -> (Subscribed, FakeBelfryDataLink, FakeBelfryDataSubscription) {
        let subscribed = try subscribe(data, open)
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened))
        return (subscribed, link, belfry)
    }

    @Test func eventsArriveOnTheMainActorInOrder() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness, remoteData(harness))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == .snapshot(seq: 1, json: Data("{\"n\":1}".utf8)))
        belfry.finish(throwing: BelfryDataError.ended(DataEnded(reason: .targetEnded)))
        guard case .ended(let error)? = await subscribed.events.next() else {
            Issue.record("expected ended")
            return
        }
        #expect(error.kind == .gone)
        #expect(error.detail == "targetEnded")
        #expect(subscribed.onMain.buffered == [true, true, true])
        harness.client.stop()
    }

    @Test func cancelDeliversNothingAfterItReturns() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = remoteData(harness)
        let (subscribed, link, belfry) = try await openLive(harness, data)
        belfry.snapshot(seq: 1, "{\"n\":1}")
        // The pump has taken the snapshot; it may still be on its way to the app.
        #expect(await belfry.pulls.next(where: { $0 >= 2 }) != nil)
        subscribed.subscription.cancel()
        let deliveredAtCancel = subscribed.events.buffered.count
        belfry.snapshot(seq: 2, "{\"n\":2}")
        // Main-queue hops run in order, so the second subscription's `opened` comes after any hop for the first.
        let second = try subscribe(data, CounterDataService.open(source: "b"))
        _ = try #require(await link.opens.next())
        #expect(await second.events.next() == .opened(Self.opened))
        #expect(subscribed.events.buffered.count == deliveredAtCancel)
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func setPausedSendsOneMessagePerChange() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness, remoteData(harness))
        subscribed.subscription.setPaused(true)
        subscribed.subscription.setPaused(true)
        #expect(await belfry.pauses.next() == 1)
        subscribed.subscription.setPaused(false)
        subscribed.subscription.setPaused(false)
        // Belfry calls on a connection go out in order: a second pause would have come before this resume.
        #expect(await belfry.resumes.next() == 1)
        #expect(belfry.pauseCount == 1)
        subscribed.subscription.cancel()
        #expect(await belfry.closes.next() == 1)
        #expect(belfry.resumeCount == 1)
        harness.client.stop()
    }

    @Test func pauseDropsPayloadsAndResumeDeliversOneFreshSnapshot() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness, remoteData(harness))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == .snapshot(seq: 1, json: Data("{\"n\":1}".utf8)))
        subscribed.subscription.setPaused(true)
        #expect(await belfry.pauses.next() == 1)
        belfry.snapshot(seq: 2, "{\"n\":2}")
        #expect(await belfry.pulls.next(where: { $0 >= 3 }) != nil)
        subscribed.subscription.setPaused(false)
        #expect(await belfry.resumes.next() == 1)
        belfry.snapshot(seq: 3, "{\"n\":3}")
        #expect(await subscribed.events.next() == .snapshot(seq: 3, json: Data("{\"n\":3}".utf8)))
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    /// The open carries `paused`, so the gateway asks nothing of the server
    /// for it until a resume, even on a connection that is already live.
    @Test func startingPausedOpensNothingUntilResumed() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = remoteData(harness)
        let (live, link, _) = try await openLive(harness, data, CounterDataService.open(source: "b"))
        let paused = try subscribe(data, paused: true)
        // Opens on a link go out in order: once this one arrives, an open of the paused one would have too.
        let other = try subscribe(data, CounterDataService.open(source: "c"))
        let otherBelfry = try #require(await link.opens.next())
        #expect(otherBelfry.open == CounterDataService.open(source: "c"))
        #expect(await other.events.next() == .opened(Self.opened))
        #expect(link.openedCount == 2)
        #expect(paused.events.buffered.isEmpty)
        paused.subscription.setPaused(false)
        let belfry = try #require(await link.opens.next())
        #expect(belfry.open == CounterDataService.open(source: "a"))
        #expect(await paused.events.next() == .opened(Self.opened))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await paused.events.next() == .snapshot(seq: 1, json: Data("{\"n\":1}".utf8)))
        paused.subscription.cancel()
        other.subscription.cancel()
        live.subscription.cancel()
        harness.client.stop()
    }

    @Test func aRequestWhoseChannelClosesIsCancelledNotAnError() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness, remoteData(harness))
        belfry.answer { _ in throw BelfryDataError.closed }
        do {
            _ = try await subscribed.subscription.request(DataRequest(name: "diff"))
            Issue.record("expected a failure")
        } catch {
            #expect(error.kind == .cancelled)
            #expect(error.category == .retryable)
        }
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func requestMapsTheServersCodeToRemoteTerminalError() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, _, belfry) = try await openLive(harness, remoteData(harness))
        let echo = DataRequest(name: "echo", params: .object(["text": .string("hi")]))
        #expect(try await subscribed.subscription.request(echo) == .object(["text": .string("hi")]))
        belfry.answer { _ in throw BelfryDataError.requestFailed(DataError(code: .notFound, message: "no such file")) }
        do {
            _ = try await subscribed.subscription.request(DataRequest(name: "diff"))
            Issue.record("expected a failure")
        } catch {
            #expect(error.kind == .gone)
            #expect(error.detail == "notFound: no such file")
        }
        subscribed.subscription.cancel()
        do {
            _ = try await subscribed.subscription.request(echo)
            Issue.record("expected a failure")
        } catch {
            #expect(error.kind == .cancelled)
        }
        harness.client.stop()
    }

    @Test func interruptedAndReopenedAreReported() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let (subscribed, link, _) = try await openLive(harness, remoteData(harness))
        link.end(.failed(code: nil, reason: "lost"))
        guard case .interrupted(let error, let attempt, let retrying)? = await subscribed.events.next() else {
            Issue.record("expected interrupted")
            return
        }
        #expect(error.kind == .connectionFailed)
        #expect(attempt == 1)
        #expect(retrying)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        let next = try #require(await harness.fake.dataLinks.next())
        _ = try #require(await next.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened))
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    private static let busy = BelfryDataError.disconnected(.policy(reason: "this device already has 2 data connections"))

    @Test func aBusyServerIsReportedAsReconnecting() async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: Self.busy)
        try await harness.connect()
        let subscribed = try subscribe(remoteData(harness))
        let event = await subscribed.events.next()
        guard case .interrupted(let error, let attempt, let retrying)? = event else {
            Issue.record("expected interrupted, got \(String(describing: event))")
            return
        }
        #expect(error.kind == .serverBusy)
        #expect(error.category == .retryable)
        #expect(error.message == "mini isn't ready for a new connection from this Mac yet.")
        #expect(attempt == 1)
        #expect(retrying)
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func aBusyServerWhileOfflineIsNotCalledReconnecting() async throws {
        let harness = try RelayHarness()
        harness.fake.failNextLink(with: Self.busy)
        try await harness.connect()
        #expect(try await harness.call(.networkChanged(online: false)).get() == .done)
        let subscribed = try subscribe(remoteData(harness))
        let event = await subscribed.events.next()
        guard case .interrupted(let error, _, let retrying)? = event else {
            Issue.record("expected interrupted, got \(String(describing: event))")
            return
        }
        #expect(!retrying)
        #expect(error.kind == .connectionFailed)
        #expect(RemoteViewStatusText.strip(.interrupted(error, lastUpdated: nil), server: "mini") == "Can't reach mini.")
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func refusedOpenEndsWithTheMappedKind() async throws {
        let harness = try RelayHarness()
        let link = FakeBelfryDataLink()
        link.refuse(next: DataError(code: .unknownService))
        harness.fake.queueLink(link)
        try await harness.connect()
        let subscribed = try subscribe(remoteData(harness))
        guard case .ended(let error)? = await subscribed.events.next() else {
            Issue.record("expected ended")
            return
        }
        #expect(error.kind == .unsupportedService)
        #expect(error.message.contains("mini"))
        // Ended is final: pausing afterwards sends nothing and delivers nothing.
        subscribed.subscription.setPaused(true)
        subscribed.subscription.cancel()
        #expect(subscribed.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func notPermittedRefusalIsReportedAndNotFinal() async throws {
        let harness = try RelayHarness()
        let first = FakeBelfryDataLink()
        first.refuse(service: "counter", with: DataError(code: .notPermitted, message: "this device may not use counter/1"))
        let second = FakeBelfryDataLink(epoch: "e2")
        harness.fake.queueLink(first)
        harness.fake.queueLink(second)
        try await harness.connect()
        let subscribed = try subscribe(remoteData(harness))
        guard case .notPermitted(let error)? = await subscribed.events.next() else {
            Issue.record("expected notPermitted")
            return
        }
        #expect(error.kind == .notPermitted)
        #expect(error.message.contains("mini"))
        first.end(.permissionsChanged(reason: BelfryCloseReason.permissionsChanged))
        let belfry = try #require(await second.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == .snapshot(seq: 1, json: Data("{\"n\":1}".utf8)))
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    // MARK: Waiting for the user (#1282, #1283)

    private static let account = FakeOIDCServer.account

    private nonisolated static func signInNeeded(later: Bool = false) -> GatewaySignInError {
        .signInRequired(GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "mini", recent: false, appUnavailable: false,
                                            accountUnreachable: later ? true : nil))
    }

    private func needsUser(_ events: AsyncMailbox<RemoteDataEvent>) async -> RemoteErrorKind? {
        guard case .needsUser(let error)? = await events.next() else { return nil }
        return error.kind
    }

    @Test func aSignInOpensWhatWaitedForIt() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNextLink(with: Self.signInNeeded())
        let data = remoteData(harness)
        let subscribed = try subscribe(data)
        #expect(await needsUser(subscribed.events) == .signInRequired)
        // Another account's sign-in opens nothing.
        data.signedIn(GatewayAccountKey(issuer: "https://other.example.test", audience: "x"))
        #expect(harness.fake.dataLinkOpenCount == 1)
        data.signedIn(GatewayAccountKey(Self.account))
        let link = try #require(await harness.fake.dataLinks.next())
        let belfry = try #require(await link.opens.next())
        #expect(await subscribed.events.next() == .opened(Self.opened))
        belfry.snapshot(seq: 1, "{\"n\":1}")
        #expect(await subscribed.events.next() == .snapshot(seq: 1, json: Data("{\"n\":1}".utf8)))
        subscribed.subscription.setPaused(true)
        #expect(await belfry.pauses.next() == 1)
        #expect(harness.fake.dataLinkOpenCount == 2)
        subscribed.subscription.cancel()
        #expect(await belfry.closes.next() == 1)
        harness.client.stop()
    }

    /// The server refuses again after the sign-in: it is asked once for each sign-in.
    @Test func aSignInThatDoesNotHelpIsTriedOnce() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        for _ in 0..<2 { harness.fake.failNextLink(with: BelfryClientError.unauthorized(BelfryAuthChallenge(error: .invalidToken))) }
        let data = remoteData(harness)
        let subscribed = try subscribe(data)
        #expect(await needsUser(subscribed.events) == .signInRejected)
        data.signedIn(GatewayAccountKey(Self.account))
        #expect(await needsUser(subscribed.events) == .signInRejected)
        #expect(harness.fake.dataLinkOpenCount == 2)
        #expect(harness.dataClock.pendingCount == 0)
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func aSignInWhileTheAnswerIsOnItsWayCounts() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNextLink(with: Self.signInNeeded())
        let data = remoteData(harness)
        let subscribed = try subscribe(data)
        data.signedIn(GatewayAccountKey(Self.account))
        #expect(await subscribed.events.next() == .opened(Self.opened))
        #expect(harness.fake.dataLinkOpenCount == 2)
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func aHiddenViewOpensAfterTheSignInOnceItIsShown() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNextLink(with: Self.signInNeeded())
        let data = remoteData(harness)
        let subscribed = try subscribe(data)
        #expect(await needsUser(subscribed.events) == .signInRequired)
        subscribed.subscription.setPaused(true)
        data.signedIn(GatewayAccountKey(Self.account))
        // The gateway has taken the paused open by the time it answers this.
        _ = try await harness.client.call(.servers)
        #expect(harness.fake.dataLinkOpenCount == 1)
        subscribed.subscription.setPaused(false)
        #expect(await subscribed.events.next() == .opened(Self.opened))
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    @Test func aCancelledSubscriptionStaysClosedAfterTheSignIn() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNextLink(with: Self.signInNeeded())
        let data = remoteData(harness)
        let subscribed = try subscribe(data)
        #expect(await needsUser(subscribed.events) == .signInRequired)
        subscribed.subscription.cancel()
        data.signedIn(GatewayAccountKey(Self.account))
        _ = try await harness.client.call(.servers)
        #expect(harness.fake.dataLinkOpenCount == 1)
        #expect(subscribed.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func pairingAgainOpensWhatWaitedForIt() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        let data = remoteData(harness)
        let (subscribed, _, _) = try await openLive(harness, data)
        _ = try await harness.client.call(.remove(pin: Self.server.pin))
        #expect(await needsUser(subscribed.events) == .notPaired)
        data.serversLoaded(pins: ["bb22"])
        data.signedIn(GatewayAccountKey(Self.account))
        #expect(harness.fake.dataLinkOpenCount == 1)
        try harness.folder.store().save(PairedDevice(pin: RelayHarness.serverPin, name: "mini", pairedAt: RelayHarness.now), address: RelayHarness.address)
        data.serversLoaded(pins: [Self.server.pin])
        #expect(await subscribed.events.next() == .opened(Self.opened))
        #expect(harness.fake.dataLinkOpenCount == 2)
        subscribed.subscription.cancel()
        harness.client.stop()
    }

    /// No token for now: the gateway keeps trying, less and less often, and nothing waits for the user.
    @Test func anUnreachableAccountIsRetried() async throws {
        let harness = try RelayHarness()
        try await harness.connect()
        harness.fake.failNextLink(with: Self.signInNeeded(later: true))
        let subscribed = try subscribe(remoteData(harness))
        guard case .interrupted(let error, 1, true)? = await subscribed.events.next() else {
            Issue.record("expected interrupted")
            return
        }
        #expect(error.kind == .signInUnavailable)
        #expect(await harness.dataClock.waitForSleepers(1))
        #expect(await harness.dataClock.advance(by: .seconds(1)) == 1)
        #expect(await subscribed.events.next() == .opened(Self.opened))
        subscribed.subscription.cancel()
        harness.client.stop()
    }
}

/// `RemoteTerminalError(dataEnded:serverName:)` and the data request errors.
nonisolated struct RemoteDataErrorMappingTests {
    private func refused(_ code: DataErrorCode) -> RemoteTerminalError {
        RemoteTerminalError(dataEnded: .refused(DataError(code: code, message: "m")), serverName: "mini")
    }

    @Test func everyRefusalCodeMapsToAKind() {
        let rows: [(DataErrorCode, RemoteErrorKind)] = [
            (.unknownService, .unsupportedService), (.unsupportedVersion, .unsupportedService), (.unsupportedDialect, .unsupportedService),
            (.notPermitted, .notPermitted), (.notFound, .gone),
            (.badParams, .invalidRequest), (.unknownRequest, .invalidRequest), (.badChannel, .invalidRequest),
            (.limit, .rateLimited), (.failed, .serverError), (.timedOut, .timedOut), (.other("tooBig"), .serverError), (.needsPermissionOnServer, .notPermitted),
        ]
        for (code, kind) in rows {
            let error = refused(code)
            #expect(error.kind == kind, "\(code)")
            #expect(error.detail == "\(code.rawValue): m")
            // A request failure maps like a refusal.
            let request = RemoteTerminalError(.dataRequestFailed(DataError(code: code, message: "m")), operation: .data, serverName: "mini")
            #expect(request == error)
        }
        #expect(refused(.limit).retry == .backoff)
        #expect(refused(.notFound).category == .gone)
    }

    @Test func everyEndReasonMapsToAKind() {
        let rows: [(DataEndReason, RemoteErrorKind)] = [
            (.targetEnded, .gone), (.permissionRemoved, .notPermitted), (.tooSlow, .connectionFailed),
            (.failed, .serverError), (.other("x"), .serverError),
        ]
        for (reason, kind) in rows {
            let error = RemoteTerminalError(dataEnded: .ended(DataEnded(reason: reason)), serverName: "mini")
            #expect(error.kind == kind, "\(reason)")
            #expect(error.detail == reason.rawValue)
        }
        #expect(RemoteTerminalError(dataEnded: .ended(DataEnded(reason: .tooSlow)), serverName: "mini").retry == .backoff)
    }

    @Test func disconnectsMapToFinalKinds() {
        func map(_ disconnect: GatewayDataDisconnect) -> RemoteTerminalError {
            RemoteTerminalError(dataEnded: .disconnected(disconnect), serverName: "mini")
        }
        let policy = map(.policy(reason: "not permitted: something new"))
        #expect(policy.kind == .notPermitted)
        #expect(policy.detail == "not permitted: something new")
        #expect(map(.policy(reason: "this device is not paired")).kind == .notPaired)
        #expect(map(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil))).kind == .signInRequired)
        #expect(map(.unauthorized(GatewayAuthChallenge(error: "invalid_token", description: nil, maxAge: nil))).kind == .signInRejected)
        #expect(map(.unauthorized(GatewayAuthChallenge(error: nil, description: nil, maxAge: nil))).remedy == .signIn)
        #expect(map(.http(status: 404)).kind == .unsupportedService)
        #expect(map(.http(status: 500)).kind == .serverError)
        #expect(map(.protocolError(code: 1002)).kind == .protocolMismatch)
        #expect(RemoteTerminalError(dataEnded: .failed(.notPaired(pin: "aa")), serverName: "mini").kind == .notPaired)
        #expect(RemoteTerminalError(dataEnded: .failed(.noAddress(pin: "aa")), serverName: "mini").kind == .noAddress)
        #expect(RemoteTerminalError(dataEnded: .failed(.keyUnavailable(reason: "r")), serverName: "mini").kind == .keyUnavailable)
        #expect(RemoteTerminalError(dataEnded: .failed(.transport(domain: NSURLErrorDomain, code: -1004, message: "")), serverName: "mini").kind == .unreachable)
        #expect(RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: "mini").kind == .connectionFailed)
        #expect(RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: "mini").retry == .backoff)
    }

    @Test func unsupportedServiceNamesTheServer() {
        let error = refused(.unknownService)
        #expect(error.message == "mini's Belfry doesn't serve this view. Update Belfry on mini.")
        #expect(error.category == .serverProblem)
        #expect(error.remedy == .none)
        #expect(error.retry == .none)
    }
}
