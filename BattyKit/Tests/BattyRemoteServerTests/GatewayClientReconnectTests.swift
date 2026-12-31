// GatewayClientReconnectTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Data subscriptions across a lost connection to BattyGateway (#1074).
nonisolated struct GatewayClientReconnectTests {
    private static let target = GatewayServerTarget(pin: "aa11")
    private static let opened = DataOpened(service: "counter", version: 1)

    private struct Subscribed {
        var handle: GatewayDataHandle
        var events = AsyncMailbox<GatewayDataEvent>()
        var id: UInt64 { handle.subscriptionID }

        /// The next event, when it is `.interrupted`.
        func interrupted() async throws -> GatewayDataInterrupted {
            let event = await events.next()
            guard case .interrupted(let interrupted)? = event else {
                throw ReconnectHarness.Failure(description: "expected interrupted, got \(String(describing: event))")
            }
            return interrupted
        }
    }

    private func subscribe(_ harness: ReconnectHarness, _ source: String = "a", paused: Bool = false) -> Subscribed {
        let events = AsyncMailbox<GatewayDataEvent>()
        let handle = harness.client.openData(target: Self.target, open: CounterDataService.open(source: source), paused: paused) { events.put($0) }
        return Subscribed(handle: handle, events: events)
    }

    private func expected(_ subscribed: Subscribed, _ source: String = "a", paused: Bool = false) -> GatewayDataOpen {
        GatewayDataOpen(subscriptionID: subscribed.id, target: Self.target, open: CounterDataService.open(source: source), paused: paused)
    }

    private func isUnavailable(_ error: GatewayCallError) -> Bool {
        if case .gatewayUnavailable = error { true } else { false }
    }

    @Test func aDroppedConnectionInterruptsThenReopensEverySubscription() async throws {
        let harness = ReconnectHarness()
        let sources = ["a", "b", "c"]
        let all = sources.map { subscribe(harness, $0) }
        let first = try await harness.acceptedPeer()
        for (subscribed, source) in zip(all, sources) {
            #expect(try await first.nextDataOpen() == expected(subscribed, source))
        }
        first.send(.dataOpened(GatewayDataOpened(subscriptionID: all[0].id, opened: Self.opened, epoch: "e1")))
        #expect(await all[0].events.next() == .opened(Self.opened, epoch: "e1"))

        first.close()
        for subscribed in all {
            let interrupted = try await subscribed.interrupted()
            #expect(interrupted.subscriptionID == subscribed.id)
            #expect(isUnavailable(interrupted.error))
            #expect(interrupted.attempt == 1)
            #expect(interrupted.retrying)
        }
        #expect(await harness.fireRetry(after: 1))
        let second = try await harness.acceptedPeer()
        for (subscribed, source) in zip(all, sources) {
            #expect(try await second.nextDataOpen() == expected(subscribed, source))
        }
        second.send(.dataOpened(GatewayDataOpened(subscriptionID: all[0].id, opened: Self.opened, epoch: "e2")))
        #expect(await all[0].events.next() == .opened(Self.opened, epoch: "e2"))
        // Each was opened once: the next message is this close.
        all[1].handle.close()
        #expect(await second.messages.next() == .dataClose(GatewayDataControl(subscriptionID: all[1].id)))
        #expect(harness.opener.count == 2)
        #expect(all.allSatisfy { $0.events.buffered.isEmpty })
        harness.client.stop()
    }

    @Test func aSilentOpenIsRetriedWhileAViewNeedsIt() async throws {
        let harness = ReconnectHarness(.hold)
        let subscribed = subscribe(harness)
        #expect(await harness.attempted(1))
        #expect(await harness.attemptClock.waitForSleepers(1))
        #expect(await harness.attemptClock.advance(by: .seconds(5)) == 1)
        let interrupted = try await subscribed.interrupted()
        #expect(isUnavailable(interrupted.error))
        #expect(interrupted.retrying)
        harness.opener.set(.connect)
        #expect(await harness.fireRetry(after: 1))
        let peer = try await harness.acceptedPeer()
        #expect(try await peer.nextDataOpen() == expected(subscribed))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    /// launchd may hold the helper's start back for up to 10 s: the attempt
    /// ends after 5 s, and the next one, 1 s later, waits for that start (#1327).
    @Test func aHelperThatStartsLateIsReachedByTheNextAttempt() async throws {
        let harness = ReconnectHarness(.hold)
        let subscribed = subscribe(harness)
        #expect(await harness.attempted(1))
        #expect(await harness.attemptClock.waitForSleepers(1))
        #expect(await harness.attemptClock.advance(by: .seconds(5)) == 1)
        #expect(try await subscribed.interrupted().retrying)
        #expect(await harness.fireRetry(after: 1))
        #expect(await harness.attempted(2))
        #expect(await harness.attemptClock.waitForSleepers(1))
        #expect(await harness.attemptClock.advance(by: .milliseconds(4999)) == 0)
        // The start answers the request that was given up too, first.
        harness.opener.releaseHeld()
        let abandoned = RawGatewayPeer(fd: try #require(await harness.opener.peers.next()))
        #expect(await abandoned.closed.next() == true)
        let peer = try await harness.acceptedPeer()
        #expect(try await peer.nextDataOpen() == expected(subscribed))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func openDataWhileUnavailableConnectsThenOpens() async throws {
        let harness = ReconnectHarness()
        await harness.makeUnavailable()
        harness.opener.set(.connect)
        let subscribed = subscribe(harness)
        let peer = try await harness.acceptedPeer()
        #expect(try await peer.nextDataOpen() == expected(subscribed))
        peer.send(.dataOpened(GatewayDataOpened(subscriptionID: subscribed.id, opened: Self.opened, epoch: "e1")))
        #expect(await subscribed.events.next() == .opened(Self.opened, epoch: "e1"))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func openDataWhileUnavailableIsInterruptedWhenTheAttemptFails() async throws {
        let harness = ReconnectHarness()
        await harness.makeUnavailable()
        let subscribed = subscribe(harness)
        let interrupted = try await subscribed.interrupted()
        #expect(isUnavailable(interrupted.error))
        #expect(interrupted.retrying)
        #expect(harness.opener.count == 2)
        #expect(await harness.clock.waitForSleepers(1))
        harness.client.stop()
    }

    @Test func manySubscriptionsShareOneAttempt() async throws {
        let harness = ReconnectHarness()
        await harness.makeUnavailable()
        harness.opener.set(.hold)
        let sources = ["a", "b", "c"]
        let all = sources.map { subscribe(harness, $0) }
        harness.client.start()
        harness.settle()
        #expect(harness.opener.count == 2)
        #expect(harness.hasNoRetry)
        harness.opener.releaseHeld()
        let peer = try await harness.acceptedPeer()
        for (subscribed, source) in zip(all, sources) {
            #expect(try await peer.nextDataOpen() == expected(subscribed, source))
        }
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func retriesBackOffFromOneToThirtySeconds() async throws {
        let harness = ReconnectHarness(.fail)
        let subscribed = subscribe(harness)
        #expect(await harness.opener.attempts.next() == 1)
        for (index, delay) in [1, 2, 4, 8, 16, 30, 30].enumerated() {
            #expect(try await subscribed.interrupted().attempt == index + 1)
            guard await harness.clock.waitForSleepers(1) else {
                Issue.record("no retry is waiting")
                break
            }
            #expect(harness.clock.pendingCount == 1)
            #expect(await harness.clock.advance(by: .milliseconds(delay * 1000 - 1)) == 0)
            #expect(await harness.clock.advance(by: .milliseconds(1)) == 1)
            #expect(await harness.opener.attempts.next() == index + 2)
        }
        harness.client.stop()
    }

    @Test func aShortConnectionKeepsTheBackoffAndALongOneResetsIt() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        // Dropped at once each time: 1 s, then 2 s, then 4 s.
        for delay in [1.0, 2, 4] {
            let peer = try await harness.acceptedPeer()
            _ = try await peer.nextDataOpen()
            peer.close()
            _ = try await subscribed.interrupted()
            #expect(await harness.fireRetry(after: delay))
        }
        let lasting = try await harness.acceptedPeer()
        _ = try await lasting.nextDataOpen()
        _ = await harness.clock.advance(by: .seconds(10))
        lasting.close()
        #expect(try await subscribed.interrupted().attempt == 1)
        #expect(await harness.fireRetry(after: 1))
        _ = try await harness.acceptedPeer()
        harness.client.stop()
    }

    @Test func aPausedSubscriptionDoesNotRetryUntilResumed() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        subscribed.handle.pause()
        #expect(await first.messages.next() == .dataPause(GatewayDataControl(subscriptionID: subscribed.id)))
        first.close()
        #expect(try await subscribed.interrupted().retrying == false)
        harness.settle()
        #expect(harness.hasNoRetry)
        _ = await harness.clock.advance(by: .seconds(60))
        harness.settle()
        #expect(harness.opener.count == 1)

        subscribed.handle.resume()
        let second = try await harness.acceptedPeer()
        // Opened with its current state, so no resume follows.
        #expect(try await second.nextDataOpen() == expected(subscribed))
        subscribed.handle.close()
        #expect(await second.messages.next() == .dataClose(GatewayDataControl(subscriptionID: subscribed.id)))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    /// A remote Tab reconnects while the only view is hidden: the view is
    /// opened again paused, once, and resumes on that connection.
    @Test func aPausedSubscriptionReopensPausedOnAnothersConnection() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await subscribed.interrupted()
        subscribed.handle.pause()
        harness.client.start()
        let second = try await harness.acceptedPeer()
        #expect(try await second.nextDataOpen() == expected(subscribed, paused: true))
        subscribed.handle.resume()
        #expect(await second.messages.next() == .dataResume(GatewayDataControl(subscriptionID: subscribed.id)))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func openedPausedWhileUnavailableWaitsForAResume() async throws {
        let harness = ReconnectHarness()
        await harness.makeUnavailable()
        harness.opener.set(.connect)
        let subscribed = subscribe(harness, paused: true)
        harness.settle()
        #expect(harness.opener.count == 1)
        #expect(harness.hasNoRetry)
        subscribed.handle.resume()
        let peer = try await harness.acceptedPeer()
        #expect(try await peer.nextDataOpen() == expected(subscribed))
        harness.client.stop()
    }

    @Test(arguments: [true, false])
    func pausingOrClosingTheLastSubscriptionCancelsTheRetry(pausing: Bool) async throws {
        let harness = ReconnectHarness()
        let one = subscribe(harness, "a")
        let two = subscribe(harness, "b")
        let peer = try await harness.acceptedPeer()
        _ = try await peer.nextDataOpen()
        _ = try await peer.nextDataOpen()
        peer.close()
        _ = try await two.interrupted()
        #expect(await harness.clock.waitForSleepers(1))
        pausing ? one.handle.pause() : one.handle.close()
        harness.settle()
        #expect(harness.clock.pendingCount == 1)
        pausing ? two.handle.pause() : two.handle.close()
        harness.settle()
        #expect(harness.hasNoRetry)
        _ = await harness.clock.advance(by: .seconds(60))
        harness.settle()
        #expect(harness.opener.count == 1)
        harness.client.stop()
    }

    @Test func withoutSubscriptionsALostConnectionIsNotRetried() async throws {
        let harness = ReconnectHarness()
        let closed = subscribe(harness)
        let peer = try await harness.acceptedPeer()
        _ = try await peer.nextDataOpen()
        closed.handle.close()
        #expect(await peer.messages.next() == .dataClose(GatewayDataControl(subscriptionID: closed.id)))
        peer.close()
        #expect(await harness.becameUnavailable())
        harness.settle()
        #expect(harness.hasNoRetry)
        #expect(harness.opener.count == 1)
        #expect(closed.events.buffered.isEmpty)
        harness.client.stop()
    }

    @Test func aTabsAttemptReplacesTheWaitingRetry() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await subscribed.interrupted()
        #expect(await harness.clock.waitForSleepers(1))
        harness.opener.set(.hold)
        // A remote Tab's retry.
        async let status = harness.client.awaitConnected()
        #expect(await harness.attempted(2))
        harness.settle()
        #expect(harness.hasNoRetry)
        _ = await harness.clock.advance(by: .seconds(60))
        harness.settle()
        #expect(harness.opener.count == 2)
        harness.opener.releaseHeld()
        let second = try await harness.acceptedPeer()
        #expect(await status == .connected(ReconnectHarness.ack))
        #expect(try await second.nextDataOpen() == expected(subscribed))
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func aRequestWhileUnavailableConnectsAtOnce() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await subscribed.interrupted()
        await #expect(throws: GatewayCallError.self) { _ = try await subscribed.handle.request(DataRequest(name: "echo")) }
        let second = try await harness.acceptedPeer()
        #expect(try await second.nextDataOpen() == expected(subscribed))
        #expect(harness.opener.count == 2)

        harness.client.stop()
        await #expect(throws: GatewayCallError.self) { _ = try await subscribed.handle.request(DataRequest(name: "echo")) }
        harness.settle()
        #expect(harness.opener.count == 2)
    }

    @Test func stopEndsSubscriptionsAndCancelsTheRetry() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await subscribed.interrupted()
        #expect(await harness.clock.waitForSleepers(1))
        harness.client.stop()
        guard case .ended(.failed(.gatewayUnavailable))? = await subscribed.events.next() else {
            Issue.record("expected ended")
            return
        }
        harness.settle()
        #expect(harness.hasNoRetry)
        _ = await harness.clock.advance(by: .seconds(60))
        subscribed.handle.resume()
        harness.settle()
        #expect(harness.opener.count == 1)

        // Started again: only what is opened from now on.
        let later = subscribe(harness, "b")
        let second = try await harness.acceptedPeer()
        #expect(try await second.nextDataOpen() == expected(later, "b"))
        later.handle.close()
        #expect(await second.messages.next() == .dataClose(GatewayDataControl(subscriptionID: later.id)))
        #expect(harness.opener.count == 2)
        #expect(subscribed.events.buffered.isEmpty)
        harness.client.stop()
    }

    /// Off and on again while the retry's own attempt is still opening: its
    /// late socket is dropped and only the new attempt connects.
    @Test func stopAndStartDuringARetryLeavesOneConnection() async throws {
        let harness = ReconnectHarness()
        let old = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await old.interrupted()
        harness.opener.set(.hold)
        #expect(await harness.fireRetry(after: 1))
        #expect(await harness.attempted(2))
        harness.client.stop()
        let new = subscribe(harness, "b")
        #expect(await harness.attempted(3))
        harness.opener.releaseHeld()
        guard let staleFD = await harness.opener.peers.next() else {
            Issue.record("no stale socket")
            return
        }
        #expect(await RawGatewayPeer(fd: staleFD).closed.next() == true)
        let second = try await harness.acceptedPeer()
        #expect(try await second.nextDataOpen() == expected(new, "b"))
        #expect(harness.opener.count == 3)
        harness.client.stop()
    }

    @Test func aVersionMismatchEndsSubscriptionsAndIsNotRetried() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        _ = try await subscribed.interrupted()
        #expect(await harness.fireRetry(after: 1))
        let second = try await harness.greetedPeer()
        second.send(.error(GatewayErrorReply(code: .protocolMismatch, message: "newer")))
        guard case .ended(.failed(.gatewayUnavailable))? = await subscribed.events.next() else {
            Issue.record("expected ended")
            return
        }
        // Only the peer's write end, so `closed` means the client has read the
        // end of the stream and closed its own.
        shutdown(second.fd, SHUT_WR)
        #expect(await second.closed.next() == true)
        let late = subscribe(harness, "b")
        guard case .ended(.failed(.gatewayUnavailable))? = await late.events.next() else {
            Issue.record("expected the late open to end at once")
            return
        }
        harness.settle()
        #expect(harness.hasNoRetry)
        #expect(harness.opener.count == 2)
        harness.client.stop()
    }

    @Test func aServerRefusalAfterReconnectingIsFinal() async throws {
        let harness = ReconnectHarness()
        let subscribed = subscribe(harness)
        let first = try await harness.acceptedPeer()
        _ = try await first.nextDataOpen()
        first.close()
        #expect(await harness.becameUnavailable())
        _ = try await subscribed.interrupted()
        #expect(await harness.fireRetry(after: 1))
        let second = try await harness.acceptedPeer()
        _ = try await second.nextDataOpen()
        second.send(.dataEnded(GatewayDataEnded(subscriptionID: subscribed.id, reason: .failed(.notPaired(pin: "aa11")))))
        #expect(await subscribed.events.next() == .ended(.failed(.notPaired(pin: "aa11"))))
        second.close()
        #expect(await harness.becameUnavailable())
        harness.settle()
        #expect(harness.hasNoRetry)
        #expect(harness.opener.count == 2)
        #expect(subscribed.events.buffered.isEmpty)
        harness.client.stop()
    }
}
