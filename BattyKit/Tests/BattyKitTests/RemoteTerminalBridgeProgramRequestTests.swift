// RemoteTerminalBridgeProgramRequestTests.swift

import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

nonisolated struct RemoteTerminalBridgeProgramRequestTests {
    /// The frames of Belfry 0187.
    enum Frames {
        static func request(_ id: String, _ body: String = #"{"v":1,"id":"5F0C2D61-7A3B-4C55-9E0B-1B2D3C4E5F60","verb":"id"}"#, requester: String = "claude") -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, body: body,
                                         requester: ClientRequester(pid: 4242, name: requester, secret: .status), wait: 110))
        }

        static func proceed(_ id: String) -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, proceed: true))
        }

        static func cancelled(_ id: String, _ reason: ClientRequestCancelReason? = .callerGone) -> StreamFrame {
            .clientRequest(ClientRequest(id: id, token: ChannelLimits.token, cancelled: true, reason: reason))
        }
    }

    private enum Heard: Equatable {
        case ready, cancelled(byProgram: Bool), withdrawn
    }

    private final class Harness: @unchecked Sendable {
        let channel = FakeRemoteChannel()
        let clock = TestClock()
        let events = AsyncMailbox<RemoteProgramRequestEvent>()
        let links = AsyncMailbox<RemoteLinkRequest>()
        let bridge: RemoteTerminalBridge

        init(role: TerminalRole = .controller, accepts: Bool = true) {
            let (events, links) = (events, links)
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeTests.server, request: .attach(terminalID: "t1", role: role),
                                          channel: channel, clock: clock, acceptsProgramRequests: accepts,
                                          onLinkRequest: { links.put($0) }, onProgramRequest: { events.put($0) })
            bridge.setSink(RecordingRemoteSink())
        }

        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeTests.grid)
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
                case .cancelled(_, let byProgram): .cancelled(byProgram: byProgram)
                case .withdrawn: .withdrawn
                }
            }
        }

        /// Sends a request to the end of `proceed` and claims it.
        func claimed(_ id: String, on open: FakeRemoteChannel.Open) throws -> UUID {
            open.events(.frame(Frames.request(id)))
            open.events(.frame(Frames.proceed(id)))
            guard case .ready(let request)? = events.buffered.last else { throw Missing() }
            #expect(bridge.claimProgramRequest(request.key))
            return request.key
        }

        struct Missing: Error {}
    }

    private func replies(_ open: FakeRemoteChannel.Open) -> [ClientRequestReply] {
        RemoteTerminalBridgeLinkRequestTests.replies(open.handle)
    }

    @Test func receivedIsSentAtOnceAndNothingElse() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Frames.request("r1")))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .received)])
        #expect(harness.heard.isEmpty)
        open.events(.frame(Frames.proceed("r1")))
        #expect(replies(open).count == 1)
        guard case .ready(let request)? = harness.events.buffered.first else {
            Issue.record("expected the request")
            return
        }
        #expect(request.requester == "claude")
        #expect(try request.message.get().action.verb == .id)
        #expect(harness.bridge.claimProgramRequest(request.key))
        #expect(!harness.bridge.claimProgramRequest(request.key))
        harness.bridge.answerProgramRequest(request.key, Data(#"{"status":"ok"}"#.utf8))
        harness.bridge.answerProgramRequest(request.key, Data("again".utf8))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .received),
                                  ClientRequestReply(id: "r1", answer: .done, body: #"{"status":"ok"}"#)])
    }

    @Test func aRequestWithoutProceedReachesNoHandler() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Frames.request("r1")))
        open.events(.frame(Frames.cancelled("r1", .timedOut)))
        open.events(.frame(Frames.proceed("r1")))
        #expect(replies(open).map(\.answer) == [.received])
        #expect(harness.heard.isEmpty)
    }

    @Test func aMalformedBodyIsARefusalWithItsAnswer() async throws {
        let harness = Harness()
        let open = try await harness.live()
        open.events(.frame(Frames.request("r1", "junk")))
        open.events(.frame(Frames.proceed("r1")))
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
        open.events(.frame(Frames.request("r1")))
        open.events(.frame(Frames.proceed("r1")))
        #expect(replies(open).isEmpty)
        #expect(harness.heard.isEmpty)
    }

    @Test func aRequestWhileTheReplayLoadsIsIgnored() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(Frames.request("r1")))
        open.events(.frame(.replayEnd))
        open.events(.frame(Frames.proceed("r1")))
        #expect(replies(open).isEmpty)
        #expect(harness.heard.isEmpty)
        // Live before, and loading again on the next stream.
        harness.bridge.reattach(role: .controller)
        let second = try #require(await harness.channel.opens.next())
        await harness.bridge.pendingAttach?.value
        second.events(.frame(Frames.request("r2")))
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
        first.events(.frame(Frames.request("r1")))
        first.events(.frame(Frames.proceed("r1")))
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
        open.events(.frame(Frames.request("r2")))
        open.events(.frame(Frames.cancelled("r1", .controlMoved)))
        open.events(.frame(Frames.cancelled("r2", .controlMoved)))
        open.events(.frame(.role(.observer)))
        open.events(.frame(Frames.proceed("r2")))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.heard == [.ready, .cancelled(byProgram: false), .withdrawn])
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
    func anUnknownCancelReasonIsACancel(reason: ClientRequestCancelReason?) async throws {
        let harness = Harness()
        let open = try await harness.live()
        let key = try harness.claimed("r1", on: open)
        open.events(.frame(Frames.cancelled("r1", reason)))
        harness.bridge.answerProgramRequest(key, Data("{}".utf8))
        #expect(harness.heard == [.ready, .cancelled(byProgram: true)])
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

    @Test func aFloodIsDroppedBeforeTheMainActor() async throws {
        let harness = Harness()
        let open = try await harness.live()
        for index in 0..<100 {
            open.events(.frame(Frames.request("r\(index)")))
            open.events(.frame(Frames.proceed("r\(index)")))
            if case .ready(let request)? = harness.events.buffered.last, harness.bridge.claimProgramRequest(request.key) {
                harness.bridge.answerProgramRequest(request.key, Data("{}".utf8))
            }
        }
        #expect(harness.heard.count == RemoteProgramRequestInbox.rateLimit)
        #expect(replies(open).filter { $0.answer == .received }.count == RemoteProgramRequestInbox.rateLimit)
        await harness.clock.advance(by: .seconds(60))
        open.events(.frame(Frames.request("late")))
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
        #expect(RemoteTabSpec(server: RemoteTerminalBridgeTests.server, request: .attach(terminalID: "t1", role: .controller)).acceptsProgramRequests)
        // Without it, a server that sends one all the same is told so, and nothing is looked at.
        let harness = Harness(accepts: false)
        let open = try await harness.live()
        #expect(open.advertisement?.accepts == ["open/1"])
        open.events(.frame(Frames.request("r1")))
        #expect(replies(open) == [ClientRequestReply(id: "r1", answer: .unsupported)])
        #expect(harness.heard.isEmpty)
    }
}
