// RemoteTerminalBridgeProgramRequestTests.swift

@testable import BattyHostTestSupport
import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteTerminalBridgeProgramRequestTests {
    private enum Heard: Equatable {
        case ready, cancelled, withdrawn
    }

    private final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let clock = TestClock()
        let events = AsyncMailbox<RemoteProgramRequestEvent>()
        let links = AsyncMailbox<RemoteLinkRequest>()
        let bridge: RemoteTerminalBridge

        init(role: TerminalRole = .controller, accepts: Bool = true) {
            let (events, links) = (events, links)
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: role),
                                          channel: channel, clock: clock, acceptsProgramRequests: accepts,
                                          onLinkRequest: { links.put($0) }, onProgramRequest: { events.put($0) })
            bridge.setSink(RecordingRemoteSink())
        }

        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func live() async throws -> FakeRemoteChannel.Open {
            let open = try await start()
            open.events(.frame(.replayEnd))
            return open
        }

        var heard: [Heard] {
            events.buffered.map { event in
                switch event {
                case .ready: .ready
                case .cancelled: .cancelled
                case .withdrawn: .withdrawn
                }
            }
        }

        /// Sends a request to the end of `proceed` and claims it.
        func claimed(_ id: String, on open: FakeRemoteChannel.Open) throws -> UUID {
            open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request(id)))
            open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed(id)))
            guard case .ready(let request)? = events.buffered.last else { throw Missing() }
            #expect(bridge.claimProgramRequest(request.key))
            return request.key
        }

        struct Missing: Error {}
    }

    private func replies(_ open: FakeRemoteChannel.Open) -> [ClientRequestReply] {
        RemoteTerminalBridgeLinkRequestFixtures.replies(open.handle)
    }

    @Test func receivedIsSentAtOnceAndNothingElse() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .received)])
        #expect(harness.heard.isEmpty)
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        #expect(replies(open).count == 1)
        guard case .ready(let request)? = harness.events.buffered.first else {
            Issue.record("expected the request")
            return
        }
        #expect(try request.message.get().action.verb == .id)
        #expect(harness.bridge.claimProgramRequest(request.key))
        #expect(!harness.bridge.claimProgramRequest(request.key))
        harness.bridge.answerProgramRequest(request.key, Data(#"{"status":"ok"}"#.utf8))
        harness.bridge.answerProgramRequest(request.key, Data("again".utf8))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .received),
                                  ClientRequestReply(id: "r1", answer: .done, body: #"{"status":"ok"}"#)])
    }

    /// What waits for an answer that is on its way hears of it once, and of one that wasn't sent too.
    @MainActor
    @Test func whetherAnAnswerWentOutIsSaid() async throws {
        for confirms in [false, true] {
            let harness = Harness()
            harness.channel.setStatus(.connected(GatewayHelloAck(
                protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey, confirmsSends: confirms)))
            let open = try await harness.live()
            #expect(harness.bridge.confirmsProgramAnswers == confirms)
            guard confirms else { continue }
            let heard = AsyncMailbox<Bool>()
            for (id, wentOut) in [("r1", true), ("r2", false)] {
                let key = try harness.claimed(id, on: open)
                harness.bridge.answerProgramRequest(key, Data("{}".utf8)) { heard.put($0) }
                #expect(replies(open).last == ClientRequestReply(id: id, answer: .done, body: "{}"))
                #expect(heard.buffered.isEmpty)
                open.handle.flushes.put(wentOut)
                #expect(await heard.next() == wentOut)
                harness.bridge.answerProgramRequest(key, Data("again".utf8)) { heard.put($0) }
                #expect(await heard.next() == false)
            }
        }
    }

    @Test func aRequestWithoutProceedReachesNoHandler() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r1", .timedOut)))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        #expect(replies(open).map(\.answer) == [.received])
        #expect(harness.heard.isEmpty)
    }

    @Test func aMalformedBodyIsARefusalWithItsAnswer() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1", "junk")))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        guard case .ready(let request)? = harness.events.buffered.first, case .failure(let refusal) = request.message else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refusal.field == "body")
    }

    @Test func anObserverIsSentNothing() async throws {
        let harness = Harness(role: .observer)
        let open = try await harness.live()
        #expect(open.advertisement == nil)
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        #expect(replies(open).isEmpty)
        #expect(harness.heard.isEmpty)
    }

    @Test func aRequestWhileTheReplayLoadsIsIgnored() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        open.events(.frame(.replayEnd))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        #expect(replies(open).isEmpty)
        #expect(harness.heard.isEmpty)
        // Live before, and loading again on the next stream.
        harness.bridge.reattach(role: .controller)
        let second = try #require(await harness.channel.opens.next())
        await harness.bridge.pendingAttach?.value
        second.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r2")))
        #expect(replies(second).isEmpty)
    }

    @Test func anAnswerForAnOldStreamIsNotSent() async throws {
        let harness = Harness()
        let first = try await harness.live()
        let key = try harness.claimed("r1", on: first)
        harness.bridge.reattach(role: .controller)
        let second = try #require(await harness.channel.opens.next())
        await harness.bridge.pendingAttach?.value
        second.events(.frame(.replayEnd))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(replies(first).map(\.answer) == [.received])
        #expect(replies(second).isEmpty)
        #expect(harness.heard == [.ready, .withdrawn])
    }

    @Test func aRequestReadyOnAnOldStreamIsNotClaimed() async throws {
        let harness = Harness()
        let first = try await harness.live()
        first.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        first.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        first.events(.ended(.finished, terminal: nil))
        guard case .ready(let request)? = harness.events.buffered.first else {
            Issue.record("expected the request")
            return
        }
        #expect(!harness.bridge.claimProgramRequest(request.key))
        #expect(harness.heard == [.ready])
    }

    /// Belfry has ended the request by then, so an answer would go nowhere.
    @Test func controlMovedWithdrawsAndSendsNothing() async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r2")))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r1", .controlMoved)))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r2", .controlMoved)))
        open.events(.frame(.role(.observer)))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r2")))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.heard == [.ready, .cancelled, .withdrawn])
        #expect(replies(open).map(\.answer) == [.received, .received])
    }

    @Test func aDemotionAloneWithdraws() async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        open.events(.frame(.role(.observer)))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.heard == [.ready, .withdrawn])
        #expect(replies(open).map(\.answer) == [.received])
    }

    @Test func yieldingToAnotherTabHereWithdraws() async throws {
        let harness = Harness()
        let open = try await harness.live()
        _ = try harness.claimed("r1", on: open)
        harness.bridge.yieldControl()
        #expect(harness.heard == [.ready, .withdrawn])
    }

    @Test(arguments: [ClientRequestCancelReason.callerGone, .timedOut, .unknown("later"), nil])
    func aCancelWithdrawsWhateverItsReason(reason: ClientRequestCancelReason?) async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r1", reason)))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.heard == [.ready, .cancelled])
        #expect(replies(open).map(\.answer) == [.received])
    }

    @Test func reattachAndCloseEndIt() async throws {
        let endings: [(RemoteTerminalBridge) -> Void] = [{ $0.reattach(role: .controller) }, { $0.close() }, { $0.detach() }]
        for end in endings {
            let harness = Harness()
            let open = try await harness.live()
            let key = try harness.claimed("r1", on: open)
            end(harness.bridge)
            await harness.bridge.pendingAttach?.value
            harness.bridge.answerProgramRequest(key, Data("{}".utf8))
            #expect(harness.heard == [.ready, .withdrawn])
            #expect(replies(open).map(\.answer) == [.received])
        }
    }

    // MARK: The answer that comes by itself

    /// The next answer with a body, after those already looked at.
    private func nextAnswer(_ open: FakeRemoteChannel.Open) async throws -> (id: String, answer: ChannelAnswer) {
        while let frame = await open.handle.sent.next() {
            if case .clientReply(let reply) = frame, reply.answer == .done {
                return (reply.id, try ChannelAnswer.decode(Data(try #require(reply.body).utf8)))
            }
        }
        throw Harness.Missing()
    }

    private static let limit = RemoteProgramRequestInbox.answerLimit

    @Test func waitingIsSentWithoutTheMainActor() async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: Self.limit - .seconds(1)) == 0)
        #expect(replies(open).map(\.answer) == [.received])
        await harness.clock.advance(by: .seconds(1))
        let (id, answer) = try await nextAnswer(open)
        #expect(id == "r1")
        #expect(answer.id == UUID(uuidString: "5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60"))
        #expect(answer.status == .waiting)
        #expect(answer.app == RemoteTerminalBridge.appName)
        #expect(open.handle.sentOnMain.buffered.last == false)
        // Only one answer, whatever comes later.
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r1", .timedOut)))
        #expect(open.handle.sent.buffered.isEmpty)
        #expect(harness.heard == [.ready])
    }

    /// The server's own time runs from there too, however late the main actor is.
    @Test func theTimeCountsFromReceived() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        await harness.clock.advance(by: .seconds(5))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        #expect(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(55))
        guard case .ready(let request)? = harness.events.buffered.last else { throw Harness.Missing() }
        #expect(harness.bridge.claimProgramRequest(request.key))
        #expect(await harness.clock.advance(by: .seconds(39)) == 0)
        try #require(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await nextAnswer(open).answer.status == .waiting)
    }

    @Test func whatNobodyClaimedIsFailedAndCantBeClaimed() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1", #"{"v":1,"id":"5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60","verb":"id","args":{"later":1}}"#)))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        guard case .ready(let request)? = harness.events.buffered.last else { throw Harness.Missing() }
        #expect(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: Self.limit)
        let answer = try await nextAnswer(open).answer
        #expect(answer.status == .failed)
        #expect(answer.message == "Batty was too busy to ask, so nothing was done; try again")
        #expect(answer.ignored == ["later"])
        // The setting wasn't looked at, and Never doesn't give the name.
        #expect(answer.mac == nil)
        #expect(!harness.bridge.claimProgramRequest(request.key))
        harness.bridge.answerProgramRequest(request.key, Data("{}".utf8))
        #expect(open.handle.sent.buffered.isEmpty)
    }

    @Test func anAnswerEndsTheTimer() async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test(arguments: [ClientRequestCancelReason.callerGone, .timedOut, .controlMoved])
    func aCancelEndsTheTimer(reason: ClientRequestCancelReason) async throws {
        let harness = Harness()
        let open = try await harness.live()
        _ = try harness.claimed("r1", on: open)
        #expect(await harness.clock.waitForSleepers(1))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.cancelled("r1", reason)))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func closingEndsTheTimer() async throws {
        let endings: [(RemoteTerminalBridge, FakeRemoteChannel.Open) -> Void] = [
            { bridge, _ in bridge.close() }, { bridge, _ in bridge.detach() }, { bridge, _ in bridge.yieldControl() },
            { _, open in open.events(.frame(.role(.observer))) },
        ]
        for end in endings {
            let harness = Harness()
            let open = try await harness.live()
            _ = try harness.claimed("r1", on: open)
            #expect(await harness.clock.waitForSleepers(1))
            end(harness.bridge, open)
            #expect(harness.clock.pendingCount == 0)
        }
    }

    @Test func anotherRequestsTimerRunsOn() async throws {
        let harness = Harness()
        let open = try await harness.live()
        let first = try harness.claimed("r1", on: open)
        #expect(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(10))
        _ = try harness.claimed("r2", on: open)
        #expect(await harness.clock.waitForSleepers(2))
        harness.bridge.answerProgramRequest(first, Data(#"{"status":"ok"}"#.utf8))
        #expect(harness.clock.pendingCount == 1)
        #expect(try await nextAnswer(open).id == "r1")
        await harness.clock.advance(by: Self.limit)
        let (id, answer) = try await nextAnswer(open)
        #expect(id == "r2" && answer.status == .waiting)
    }

    @Test func aVerbThatOnlyTellsGetsNoTimer() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("tell", wait: 10)))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("tell")))
        _ = try harness.claimed("ask", on: open)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: Self.limit) == 1)
        #expect(try await nextAnswer(open).id == "ask")
    }

    @Test func aFloodIsDroppedBeforeTheMainActor() async throws {
        let harness = Harness()
        let open = try await harness.live()
        for index in 0..<100 {
            open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r\(index)")))
            open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r\(index)")))
            if case .ready(let request)? = harness.events.buffered.last, harness.bridge.claimProgramRequest(request.key) {
                harness.bridge.answerProgramRequest(request.key, Data("{}".utf8))
            }
        }
        #expect(harness.heard.count == RemoteProgramRequestInbox.rateLimit)
        #expect(replies(open).filter { $0.answer == .received }.count == RemoteProgramRequestInbox.rateLimit)
        await harness.clock.advance(by: .seconds(60))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("late")))
        #expect(replies(open).last == ClientRequestReply(id: "late", answer: .received))
    }

    @Test func linksStillWorkBesideARequest() async throws {
        let harness = Harness()
        let open = try await harness.live()
        #expect(open.advertisement?.accepts == ["open/1", "batty/1"])
        _ = try harness.claimed("r1", on: open)
        open.events(.frame(RemoteTerminalBridgeLinkRequestTests.request("link")))
        #expect(harness.links.buffered.map(\.id) == ["link"])
        harness.bridge.answerLinkRequest("link", .opened)
        #expect(replies(open).last == ClientRequestReply(id: "link", answer: .opened))
        open.events(.frame(RemoteTerminalBridgeLinkRequestTests.request("other", token: "show/1")))
        #expect(replies(open).last == ClientRequestReply(id: "other", answer: .unsupported))
    }

    @Test @MainActor func theAdvertisementListsBatty1() async throws {
        #expect(RemoteTerminalBridge.controllerAdvertisement.accepts == ["open/1", "batty/1"])
        #expect(RemoteTabSpec(server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller)).acceptsProgramRequests)
        // Without it, a server that sends one all the same is told so, and nothing is looked at.
        let harness = Harness(accepts: false)
        let open = try await harness.live()
        #expect(open.advertisement?.accepts == ["open/1"])
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .unsupported)])
        #expect(harness.heard.isEmpty)
    }
}
